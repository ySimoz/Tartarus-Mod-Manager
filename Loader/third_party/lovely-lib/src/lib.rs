use regex::RegexBuilder;
use serde::Deserialize;
use std::collections::HashMap;
use std::ffi::{CStr, c_char, c_int};
use std::fs;
use std::panic::{self, AssertUnwindSafe};
use std::path::{Path, PathBuf};

#[derive(Debug, Deserialize, Default)]
struct Manifest {
    #[serde(default)]
    priority: i32,
}

#[derive(Debug, Deserialize)]
struct PatchFile {
    #[serde(default)]
    manifest: Manifest,
    #[serde(default)]
    vars: HashMap<String, toml::Value>,
    #[serde(default)]
    patches: Vec<PatchEntry>,
}

#[derive(Debug, Deserialize)]
struct PatchEntry {
    pattern: Option<PatternPatch>,
    regex: Option<RegexPatch>,
    copy: Option<CopyPatch>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Position {
    Before,
    After,
    At,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "lowercase")]
enum CopyPosition {
    Prepend,
    Append,
}

#[derive(Debug, Clone, Deserialize)]
struct PatternPatch {
    target: String,
    pattern: String,
    position: Position,
    payload: String,
    #[serde(default)]
    match_indent: bool,
    times: Option<usize>,
}

#[derive(Debug, Clone, Deserialize)]
struct RegexPatch {
    target: String,
    pattern: String,
    position: Position,
    payload: String,
    times: Option<usize>,
    line_prepend: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
struct CopyPatch {
    target: String,
    position: CopyPosition,
    sources: Vec<String>,
}

#[derive(Debug, Clone)]
enum PatchKind {
    Pattern(PatternPatch),
    Regex(RegexPatch),
    Copy {
        patch: CopyPatch,
        mod_root: PathBuf,
        vars: HashMap<String, String>,
    },
}

#[derive(Debug, Clone)]
struct LoadedRule {
    priority: i32,
    order: usize,
    target: String,
    kind: PatchKind,
}

pub struct LovelyPatcher {
    rules: Vec<LoadedRule>,
}

impl LovelyPatcher {
    pub fn from_plugins_dir(plugins_dir: &Path) -> Self {
        let mut rules = Vec::new();
        let mut order = 0usize;

        if let Ok(entries) = fs::read_dir(plugins_dir) {
            let mut mod_dirs: Vec<PathBuf> = entries
                .filter_map(|e| e.ok().map(|entry| entry.path()))
                .filter(|p| p.is_dir())
                .collect();
            mod_dirs.sort();

            for mod_root in mod_dirs {
                let mut toml_files = Vec::new();
                let root_toml = mod_root.join("lovely.toml");
                if root_toml.is_file() {
                    toml_files.push(root_toml);
                }
                let nested_dir = mod_root.join("lovely");
                if nested_dir.is_dir() {
                    collect_toml_recursive(&nested_dir, &mut toml_files);
                }
                toml_files.sort();

                for toml_path in toml_files {
                    if let Ok(raw) = fs::read_to_string(&toml_path) {
                        let content = normalize_text(&raw);
                        if let Ok(parsed) = toml::from_str::<PatchFile>(&content) {
                            let priority = parsed.manifest.priority;
                            let vars = extract_vars(&parsed.vars);
                            for entry in parsed.patches {
                                if let Some(mut p) = entry.pattern {
                                    p.pattern = interpolate_vars(&p.pattern, &vars);
                                    p.payload = interpolate_vars(&p.payload, &vars);
                                    rules.push(LoadedRule {
                                        priority,
                                        order,
                                        target: p.target.clone(),
                                        kind: PatchKind::Pattern(p),
                                    });
                                    order += 1;
                                } else if let Some(mut r) = entry.regex {
                                    r.pattern = interpolate_vars(&r.pattern, &vars);
                                    r.payload = interpolate_vars(&r.payload, &vars);
                                    rules.push(LoadedRule {
                                        priority,
                                        order,
                                        target: r.target.clone(),
                                        kind: PatchKind::Regex(r),
                                    });
                                    order += 1;
                                } else if let Some(c) = entry.copy {
                                    rules.push(LoadedRule {
                                        priority,
                                        order,
                                        target: c.target.clone(),
                                        kind: PatchKind::Copy {
                                            patch: c,
                                            mod_root: mod_root.clone(),
                                            vars: vars.clone(),
                                        },
                                    });
                                    order += 1;
                                }
                            }
                        }
                    }
                }
            }
        }

        rules.sort_by_key(|r| (r.priority, r.order));
        Self { rules }
    }

    pub fn patch_count(&self) -> usize {
        self.rules.len()
    }

    pub fn apply(&self, chunk_name: &str, input: &str) -> Option<String> {
        let mut current = input.to_string();
        let mut modified = false;

        for rule in &self.rules {
            if !target_matches(chunk_name, &rule.target) {
                continue;
            }
            let next = match &rule.kind {
                PatchKind::Pattern(p) => apply_pattern(&current, p),
                PatchKind::Regex(r) => apply_regex(&current, r),
                PatchKind::Copy { patch, mod_root, vars } => {
                    apply_copy(&current, patch, mod_root, vars)
                }
            };
            if let Some(updated) = next {
                current = updated;
                modified = true;
            }
        }

        if modified { Some(current) } else { None }
    }
}

fn normalize_text(raw: &str) -> String {
    let stripped = raw.strip_prefix('\u{feff}').unwrap_or(raw);
    if stripped.contains("\r\n") {
        stripped.replace("\r\n", "\n")
    } else {
        stripped.to_string()
    }
}

fn collect_toml_recursive(dir: &Path, out: &mut Vec<PathBuf>) {
    if let Ok(entries) = fs::read_dir(dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                collect_toml_recursive(&path, out);
            } else if path.extension().and_then(|e| e.to_str()) == Some("toml") {
                out.push(path);
            }
        }
    }
}

fn normalize_path(raw: &str) -> String {
    let mut s = raw.trim().replace('\\', "/");
    if let Some(stripped) = s.strip_prefix('@') {
        s = stripped.to_string();
    }
    while let Some(stripped) = s.strip_prefix("./") {
        s = stripped.to_string();
    }
    while let Some(stripped) = s.strip_prefix('/') {
        s = stripped.to_string();
    }
    s
}

fn target_matches(chunk_name: &str, target: &str) -> bool {
    let chunk = normalize_path(chunk_name);
    let tgt = normalize_path(target);
    if chunk.is_empty() || tgt.is_empty() {
        return false;
    }
    let matches_one = |candidate: &str| {
        candidate == tgt
            || candidate.ends_with(&format!("/{tgt}"))
            || tgt.ends_with(&format!("/{candidate}"))
    };
    if matches_one(&chunk) {
        return true;
    }
    if !chunk.ends_with(".lua") {
        return matches_one(&format!("{chunk}.lua"));
    }
    false
}

fn extract_vars(raw: &HashMap<String, toml::Value>) -> HashMap<String, String> {
    let mut out = HashMap::with_capacity(raw.len());
    for (k, v) in raw {
        match v {
            toml::Value::String(s) => {
                out.insert(k.clone(), s.clone());
            }
            toml::Value::Integer(n) => {
                out.insert(k.clone(), n.to_string());
            }
            toml::Value::Float(f) => {
                out.insert(k.clone(), f.to_string());
            }
            toml::Value::Boolean(b) => {
                out.insert(k.clone(), b.to_string());
            }
            _ => {}
        }
    }
    out
}

fn interpolate_vars(text: &str, vars: &HashMap<String, String>) -> String {
    if vars.is_empty() || !text.contains("{{") {
        return text.to_string();
    }
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(open_idx) = rest.find("{{") {
        out.push_str(&rest[..open_idx]);
        let after_open = &rest[open_idx + 2..];
        if let Some(close_idx) = after_open.find("}}") {
            let inner = after_open[..close_idx].trim();
            if let Some(var_part) = inner.strip_prefix("lovely:") {
                let key = var_part.trim();
                if let Some(val) = vars.get(key) {
                    out.push_str(val);
                    rest = &after_open[close_idx + 2..];
                    continue;
                }
            }
        }
        out.push_str("{{");
        rest = after_open;
    }
    out.push_str(rest);
    out
}

fn leading_indent(line: &str) -> &str {
    let len = line.bytes().take_while(|b| *b == b' ' || *b == b'\t').count();
    &line[..len]
}

fn line_indent_at(text: &str, byte_index: usize) -> &str {
    let line_start = text[..byte_index].rfind('\n').map_or(0, |i| i + 1);
    leading_indent(&text[line_start..byte_index])
}

fn indent_payload(payload: &str, indent: &str) -> String {
    if indent.is_empty() {
        return payload.to_string();
    }
    let mut out = String::with_capacity(payload.len() + indent.len() * 4);
    for (idx, part) in payload.split('\n').enumerate() {
        if idx > 0 {
            out.push('\n');
        }
        if !part.is_empty() {
            out.push_str(indent);
            out.push_str(part);
        }
    }
    out
}

fn apply_pattern(input: &str, patch: &PatternPatch) -> Option<String> {
    if patch.pattern.is_empty() {
        return None;
    }

    let normalized_storage;
    let source = if input.contains(&patch.pattern) {
        input
    } else if input.contains("\r\n") {
        normalized_storage = input.replace("\r\n", "\n");
        if !normalized_storage.contains(&patch.pattern) {
            return apply_pattern_line_trimmed(normalized_storage.as_str(), patch);
        }
        normalized_storage.as_str()
    } else {
        return apply_pattern_line_trimmed(input, patch);
    };

    let mut out = String::with_capacity(source.len() + patch.payload.len());
    let mut cursor = 0usize;
    let mut count = 0usize;
    let max_times = patch.times.unwrap_or(usize::MAX);

    while count < max_times {
        let Some(rel_pos) = source[cursor..].find(&patch.pattern) else {
            break;
        };
        let match_start = cursor + rel_pos;
        let match_end = match_start + patch.pattern.len();
        let payload = if patch.match_indent {
            indent_payload(&patch.payload, line_indent_at(source, match_start))
        } else {
            patch.payload.clone()
        };

        out.push_str(&source[cursor..match_start]);
        match patch.position {
            Position::Before => {
                out.push_str(&payload);
                out.push_str(&source[match_start..match_end]);
            }
            Position::After => {
                out.push_str(&source[match_start..match_end]);
                out.push_str(&payload);
            }
            Position::At => {
                out.push_str(&payload);
            }
        }
        cursor = match_end;
        count += 1;
    }

    if count == 0 {
        return apply_pattern_line_trimmed(source, patch);
    }
    out.push_str(&source[cursor..]);
    Some(out)
}

struct LineSpan<'a> {
    start: usize,
    content_end: usize,
    end: usize,
    trimmed: &'a str,
}

fn split_line_spans(text: &str) -> Vec<LineSpan<'_>> {
    let mut spans = Vec::new();
    let mut start = 0usize;
    let bytes = text.as_bytes();
    while start < bytes.len() {
        let rel_nl = text[start..].find('\n');
        let (content_end, end) = match rel_nl {
            Some(off) => (start + off, start + off + 1),
            None => (text.len(), text.len()),
        };
        spans.push(LineSpan {
            start,
            content_end,
            end,
            trimmed: text[start..content_end].trim(),
        });
        start = end;
    }
    spans
}

fn apply_pattern_line_trimmed(source: &str, patch: &PatternPatch) -> Option<String> {
    let trimmed_pattern = patch.pattern.trim();
    if trimmed_pattern.is_empty() {
        return None;
    }
    let pat_lines: Vec<&str> = trimmed_pattern.split('\n').map(str::trim).collect();
    if pat_lines.is_empty() {
        return None;
    }
    let lines = split_line_spans(source);
    if lines.len() < pat_lines.len() {
        return None;
    }

    let max_times = patch.times.unwrap_or(usize::MAX);
    let mut out = String::with_capacity(source.len() + patch.payload.len());
    let mut cursor = 0usize;
    let mut count = 0usize;
    let mut i = 0usize;

    while i <= lines.len() - pat_lines.len() && count < max_times {
        let matched_all = (0..pat_lines.len()).all(|k| lines[i + k].trimmed == pat_lines[k]);
        if !matched_all {
            i += 1;
            continue;
        }

        let match_start = lines[i].start;
        let last = &lines[i + pat_lines.len() - 1];
        let match_end = last.end;
        let had_newline = match_end > last.content_end;
        let indent = leading_indent(&source[lines[i].start..lines[i].content_end]);

        let mut payload = if patch.match_indent {
            indent_payload(&patch.payload, indent)
        } else {
            patch.payload.clone()
        };

        out.push_str(&source[cursor..match_start]);
        match patch.position {
            Position::Before => {
                if !payload.ends_with('\n') {
                    payload.push('\n');
                }
                out.push_str(&payload);
                out.push_str(&source[match_start..match_end]);
            }
            Position::After => {
                out.push_str(&source[match_start..match_end]);
                if !had_newline && !payload.starts_with('\n') {
                    out.push('\n');
                }
                out.push_str(&payload);
                if had_newline && !payload.ends_with('\n') {
                    out.push('\n');
                }
            }
            Position::At => {
                if had_newline && !payload.ends_with('\n') {
                    payload.push('\n');
                }
                out.push_str(&payload);
            }
        }

        cursor = match_end;
        count += 1;
        i += pat_lines.len();
    }

    if count == 0 {
        return None;
    }
    out.push_str(&source[cursor..]);
    Some(out)
}

fn apply_regex(input: &str, patch: &RegexPatch) -> Option<String> {
    let re = RegexBuilder::new(&patch.pattern).multi_line(true).build().ok()?;
    let max_times = patch.times.unwrap_or(usize::MAX);

    let mut out = String::with_capacity(input.len() + patch.payload.len());
    let mut cursor = 0usize;
    let mut count = 0usize;

    for m in re.find_iter(input) {
        if count >= max_times {
            break;
        }
        let match_start = m.start();
        let match_end = m.end();
        let mut payload = patch.payload.clone();
        if let Some(prefix) = &patch.line_prepend {
            payload = indent_payload(&payload, prefix);
        }

        out.push_str(&input[cursor..match_start]);
        match patch.position {
            Position::Before => {
                out.push_str(&payload);
                out.push_str(m.as_str());
            }
            Position::After => {
                out.push_str(m.as_str());
                out.push_str(&payload);
            }
            Position::At => {
                out.push_str(&payload);
            }
        }
        cursor = match_end;
        count += 1;
    }

    if count == 0 {
        return None;
    }
    out.push_str(&input[cursor..]);
    Some(out)
}

fn apply_copy(
    input: &str,
    patch: &CopyPatch,
    mod_root: &Path,
    vars: &HashMap<String, String>,
) -> Option<String> {
    let mut combined = String::new();
    for src in &patch.sources {
        let rel = normalize_path(src);
        let path = mod_root.join(rel);
        if let Ok(raw) = fs::read_to_string(path) {
            let content = interpolate_vars(&normalize_text(&raw), vars);
            if !combined.is_empty() {
                combined.push('\n');
            }
            combined.push_str(&content);
        }
    }
    if combined.is_empty() {
        return None;
    }

    let result = match patch.position {
        CopyPosition::Prepend => format!("{combined}\n{input}"),
        CopyPosition::Append => format!("{input}\n{combined}"),
    };
    Some(result)
}

#[no_mangle]
pub extern "C" fn lovely_init(plugins_dir: *const c_char) -> *mut LovelyPatcher {
    if plugins_dir.is_null() {
        return std::ptr::null_mut();
    }
    let result = panic::catch_unwind(|| {
        let c_str = unsafe { CStr::from_ptr(plugins_dir) };
        let path_str = c_str.to_str().unwrap_or_default();
        Box::into_raw(Box::new(LovelyPatcher::from_plugins_dir(Path::new(path_str))))
    });
    result.unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn lovely_patch_count(patcher: *const LovelyPatcher) -> usize {
    if patcher.is_null() {
        return 0;
    }
    panic::catch_unwind(AssertUnwindSafe(|| unsafe { (*patcher).patch_count() })).unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn lovely_apply_patches(
    patcher: *const LovelyPatcher,
    chunk_name: *const c_char,
    input_buf: *const c_char,
    input_len: usize,
    out_buf: *mut *mut c_char,
    out_len: *mut usize,
) -> c_int {
    if patcher.is_null() || chunk_name.is_null() || input_buf.is_null() || out_buf.is_null() || out_len.is_null() {
        return 0;
    }
    let result = panic::catch_unwind(AssertUnwindSafe(|| unsafe {
        *out_buf = std::ptr::null_mut();
        *out_len = 0;

        let name = match CStr::from_ptr(chunk_name).to_str() {
            Ok(s) => s,
            Err(_) => return 0,
        };
        let bytes = std::slice::from_raw_parts(input_buf as *const u8, input_len);
        let input = match std::str::from_utf8(bytes) {
            Ok(s) => s,
            Err(_) => return 0,
        };

        let Some(patched) = (*patcher).apply(name, input) else {
            return 0;
        };

        let mut boxed = patched.into_bytes().into_boxed_slice();
        let len = boxed.len();
        let ptr = boxed.as_mut_ptr() as *mut c_char;
        std::mem::forget(boxed);
        *out_buf = ptr;
        *out_len = len;
        1
    }));
    result.unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn lovely_free_buffer(buf: *mut c_char, len: usize) {
    if buf.is_null() || len == 0 {
        return;
    }
    let _ = panic::catch_unwind(AssertUnwindSafe(|| unsafe {
        let slice = std::slice::from_raw_parts_mut(buf as *mut u8, len);
        drop(Box::from_raw(slice));
    }));
}

#[no_mangle]
pub extern "C" fn lovely_destroy(patcher: *mut LovelyPatcher) {
    if patcher.is_null() {
        return;
    }
    let _ = panic::catch_unwind(AssertUnwindSafe(|| unsafe {
        drop(Box::from_raw(patcher));
    }));
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    #[test]
    fn pattern_and_indent_and_priority() {
        let tmp = std::env::temp_dir().join(format!("lovely_test_{}", std::process::id()));
        let mod_a = tmp.join("ModA");
        let mod_b = tmp.join("ModB");
        fs::create_dir_all(&mod_a).unwrap();
        fs::create_dir_all(&mod_b).unwrap();

        fs::write(
            mod_a.join("lovely.toml"),
            r#"
[manifest]
priority = 10

[[patches]]
[patches.pattern]
target = "Scripts/RoomLogic.lua"
pattern = "gold = 0"
position = "at"
payload = "gold = 999"
match_indent = false
"#,
        )
        .unwrap();

        fs::write(
            mod_b.join("lovely.toml"),
            r#"
[manifest]
priority = 1

[[patches]]
[patches.pattern]
target = "RoomLogic.lua"
pattern = "local function Init()"
position = "after"
payload = "\nlocal hooked = true"
match_indent = true
"#,
        )
        .unwrap();

        let patcher = LovelyPatcher::from_plugins_dir(&tmp);
        assert_eq!(patcher.patch_count(), 2);

        let src = "  local function Init()\n    local gold = 0\n  end\n";
        let out = patcher.apply("@Scripts/RoomLogic.lua", src).unwrap();
        assert!(out.contains("  local hooked = true"));
        assert!(out.contains("local gold = 999"));

        let out_extless = patcher.apply("RoomLogic", src).unwrap();
        assert!(out_extless.contains("local gold = 999"));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn regex_and_copy_and_ffi_roundtrip() {
        let tmp = std::env::temp_dir().join(format!("lovely_ffi_{}", std::process::id()));
        let mod_dir = tmp.join("CopyMod");
        fs::create_dir_all(&mod_dir).unwrap();
        fs::write(mod_dir.join("extra.lua"), "-- copied header").unwrap();
        fs::write(
            mod_dir.join("lovely.toml"),
            r#"
[manifest]
priority = 0

[[patches]]
[patches.copy]
target = "TestScript.lua"
position = "prepend"
sources = ["extra.lua"]

[[patches]]
[patches.regex]
target = "TestScript.lua"
pattern = "hp = \\d+"
position = "at"
payload = "hp = 500"
times = 1
"#,
        )
        .unwrap();

        let c_dir = CString::new(tmp.to_str().unwrap()).unwrap();
        let patcher = lovely_init(c_dir.as_ptr());
        assert!(!patcher.is_null());
        assert_eq!(lovely_patch_count(patcher), 2);

        let name = CString::new("@TestScript.lua").unwrap();
        let input = "local hp = 50\nlocal hp = 75\n";
        let mut out_ptr: *mut c_char = std::ptr::null_mut();
        let mut out_len: usize = 0;
        let changed = lovely_apply_patches(
            patcher,
            name.as_ptr(),
            input.as_ptr() as *const c_char,
            input.len(),
            &mut out_ptr,
            &mut out_len,
        );
        assert_eq!(changed, 1);
        let result = unsafe {
            let slice = std::slice::from_raw_parts(out_ptr as *const u8, out_len);
            std::str::from_utf8(slice).unwrap().to_string()
        };
        assert!(result.starts_with("-- copied header\n"));
        assert!(result.contains("local hp = 500\nlocal hp = 75\n"));

        lovely_free_buffer(out_ptr, out_len);
        lovely_destroy(patcher);
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn handles_bom_and_crlf_in_lovely_toml_and_input() {
        let tmp = std::env::temp_dir().join(format!("lovely_crlf_{}", std::process::id()));
        let mod_dir = tmp.join("WinMod");
        fs::create_dir_all(&mod_dir).unwrap();

        let toml_content = "\u{feff}[manifest]\r\npriority = 0\r\n\r\n[[patches]]\r\n[patches.pattern]\r\ntarget = \"Main.lua\"\r\npattern = \"\"\"local x = 1\r\nlocal y = 2\"\"\"\r\nposition = \"after\"\r\npayload = \"\\nlocal z = 3\"\r\n";
        fs::write(mod_dir.join("lovely.toml"), toml_content).unwrap();

        let patcher = LovelyPatcher::from_plugins_dir(&tmp);
        assert_eq!(patcher.patch_count(), 1);

        let crlf_input = "local x = 1\r\nlocal y = 2\r\n";
        let out = patcher.apply("Main", crlf_input).unwrap();
        assert!(out.contains("local z = 3"));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn vars_interpolation_and_trimmed_line_pattern_matching() {
        let tmp = std::env::temp_dir().join(format!("lovely_vars_{}", std::process::id()));
        let mod_dir = tmp.join("VarsMod");
        fs::create_dir_all(&mod_dir).unwrap();
        fs::write(mod_dir.join("header.lua"), "local h = {{lovely:env}}.init()").unwrap();
        fs::write(
            mod_dir.join("lovely.toml"),
            r#"
[manifest]
priority = 0

[vars]
env = "rom.mods['VarsMod'].lovely_env"

[[patches]]
[patches.copy]
target = "KeepsakeLogic.lua"
position = "prepend"
sources = ["header.lua"]

[[patches]]
[patches.pattern]
target = "KeepsakeLogic.lua"
pattern = '''
local a = 1
    local b = 2
    '''
position = "at"
payload = '''
local t = {{1, 2}}
{{lovely:env}}.apply(t)
'''
match_indent = true
times = 1

[[patches]]
[patches.regex]
target = "KeepsakeLogic.lua"
pattern = 'local flag = false'
position = "after"
payload = "\nlocal extra = {{ lovely:env }}.check()"
times = 1
"#,
        )
        .unwrap();

        let patcher = LovelyPatcher::from_plugins_dir(&tmp);
        assert_eq!(patcher.patch_count(), 3);

        let input = "function Test()\n\t\tlocal a = 1\n\t\tlocal b = 2\n\tlocal flag = false\nend\n";
        let out = patcher.apply("KeepsakeLogic.lua", input).unwrap();
        assert!(!out.contains("{{lovely:"));
        assert!(!out.contains("{{ lovely:"));
        assert!(out.contains("local h = rom.mods['VarsMod'].lovely_env.init()"));
        assert!(out.contains("\t\tlocal t = {{1, 2}}\n\t\trom.mods['VarsMod'].lovely_env.apply(t)\n"));
        assert!(out.contains("local extra = rom.mods['VarsMod'].lovely_env.check()"));

        let _ = fs::remove_dir_all(&tmp);
    }
}
