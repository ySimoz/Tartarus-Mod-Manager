#include "imgui.h"

#include <cassert>
#include <cmath>
#include <cstdio>
#include <unistd.h>
#include <vector>

namespace {

struct DrawDataSnapshot {
    ImDrawData data;
    std::vector<ImDrawList*> owned_lists;

    ~DrawDataSnapshot() { clear(); }

    void clear() {
        for (ImDrawList* dl : owned_lists) {
            IM_DELETE(dl);
        }
        owned_lists.clear();
        data.Clear();
    }

    void capture_from(const ImDrawData* src) {
        clear();
        if (!src || !src->Valid) return;
        data.Valid = true;
        data.CmdListsCount = 0;
        data.TotalIdxCount = 0;
        data.TotalVtxCount = 0;
        data.DisplayPos = src->DisplayPos;
        data.DisplaySize = src->DisplaySize;
        data.FramebufferScale = src->FramebufferScale;
        data.OwnerViewport = src->OwnerViewport;
        for (int i = 0; i < src->CmdLists.Size; ++i) {
            if (!src->CmdLists[i]) continue;
            ImDrawList* cloned = src->CmdLists[i]->CloneOutput();
            owned_lists.push_back(cloned);
            data.CmdLists.push_back(cloned);
            data.CmdListsCount = data.CmdLists.Size;
            data.TotalIdxCount += cloned->IdxBuffer.Size;
            data.TotalVtxCount += cloned->VtxBuffer.Size;
        }
    }
};

struct SurfaceMetrics {
    float disp_w;
    float disp_h;
    float fb_sx;
    float fb_sy;
};

SurfaceMetrics compute_surface_metrics(float tex_w, float tex_h, float bounds_w, float bounds_h, float contents_scale) {
    float dw = bounds_w;
    float dh = bounds_h;
    if (dw <= 0.0f || dh <= 0.0f) {
        const float cs = contents_scale > 0.0f ? contents_scale : 1.0f;
        dw = tex_w / cs;
        dh = tex_h / cs;
    }
    return SurfaceMetrics{dw, dh, tex_w / dw, tex_h / dh};
}

void map_mouse_to_imgui(float pt_x, float pt_y, float bw, float bh, bool is_flipped, float dw, float dh, float* out_x, float* out_y) {
    const float y_top = is_flipped ? pt_y : (bh - pt_y);
    *out_x = (pt_x / bw) * dw;
    *out_y = (y_top / bh) * dh;
}

}  // namespace

int main() {
    IMGUI_CHECKVERSION();
    ImGuiContext* ctx = ImGui::CreateContext();
    ImGuiIO& io = ImGui::GetIO();
    io.IniFilename = nullptr;
    io.DisplaySize = ImVec2(1280.0f, 720.0f);
    io.DeltaTime = 1.0f / 60.0f;

    const char* ttf_path = "/System/Library/Fonts/HelveticaNeue.ttc";
    if (access(ttf_path, R_OK) == 0) {
        ImFontConfig font_cfg;
        font_cfg.FontNo = 0;
        font_cfg.OversampleH = 2;
        font_cfg.OversampleV = 2;
        font_cfg.PixelSnapH = true;
        font_cfg.RasterizerDensity = 2.0f;
        ImFont* font = io.Fonts->AddFontFromFileTTF(ttf_path, 16.0f, &font_cfg);
        assert(font != nullptr);
    }

    unsigned char* pixels = nullptr;
    int width = 0, height = 0;
    io.Fonts->GetTexDataAsRGBA32(&pixels, &width, &height);
    assert(pixels != nullptr && width > 0 && height > 0);
    io.Fonts->SetTexID((ImTextureID)1);

    // LG 4K scaled case: drawable 2560x1440, layer.bounds 2560x1440, contentsScale 2.0
    {
        const SurfaceMetrics m = compute_surface_metrics(2560.0f, 1440.0f, 2560.0f, 1440.0f, 2.0f);
        assert(std::fabs(m.disp_w - 2560.0f) < 0.01f);
        assert(std::fabs(m.disp_h - 1440.0f) < 0.01f);
        assert(std::fabs(m.fb_sx - 1.0f) < 0.01f);
        assert(std::fabs(m.fb_sy - 1.0f) < 0.01f);
        float mx = 0.0f, my = 0.0f;
        map_mouse_to_imgui(640.0f, 1080.0f, 2560.0f, 1440.0f, false, m.disp_w, m.disp_h, &mx, &my);
        assert(std::fabs(mx - 640.0f) < 0.01f);
        assert(std::fabs(my - 360.0f) < 0.01f);
    }

    // Retina 2x case: drawable 5120x2880, layer.bounds 2560x1440, contentsScale 2.0
    {
        const SurfaceMetrics m = compute_surface_metrics(5120.0f, 2880.0f, 2560.0f, 1440.0f, 2.0f);
        assert(std::fabs(m.disp_w - 2560.0f) < 0.01f);
        assert(std::fabs(m.disp_h - 1440.0f) < 0.01f);
        assert(std::fabs(m.fb_sx - 2.0f) < 0.01f);
        assert(std::fabs(m.fb_sy - 2.0f) < 0.01f);
        float mx = 0.0f, my = 0.0f;
        map_mouse_to_imgui(640.0f, 1080.0f, 2560.0f, 1440.0f, false, m.disp_w, m.disp_h, &mx, &my);
        assert(std::fabs(mx - 640.0f) < 0.01f);
        assert(std::fabs(my - 360.0f) < 0.01f);
    }

    ImGui::NewFrame();
    if (ImGui::BeginMainMenuBar()) {
        ImGui::TextUnformatted("Tartarus");
        if (ImGui::BeginMenu("ModMenu")) {
            ImGui::MenuItem("Sample Action");
            ImGui::EndMenu();
        }
        ImGui::EndMainMenuBar();
    }
    ImGui::PushStyleColor(ImGuiCol_Text, ImVec4(0.95f, 0.95f, 0.95f, 1.0f));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(8.0f, 8.0f));
    ImGui::BeginDisabled(true);
    if (ImGui::Begin("ModPanel", nullptr, ImGuiWindowFlags_AlwaysAutoResize)) {
        if (ImGui::BeginChild("InnerRegion", ImVec2(120.0f, 60.0f), ImGuiChildFlags_Borders)) {
            ImGui::TextUnformatted("Child text");
        }
        ImGui::EndChild();
    }
    ImGui::End();
    ImGui::EndDisabled();
    ImGui::PopStyleVar(1);
    ImGui::PopStyleColor(1);
    ImGui::Render();

    DrawDataSnapshot producer;
    producer.capture_from(ImGui::GetDrawData());
    assert(producer.data.Valid);
    assert(producer.data.CmdListsCount == producer.data.CmdLists.Size);
    assert(producer.data.CmdListsCount >= 1);

    DrawDataSnapshot consumer;
    consumer.capture_from(&producer.data);
    assert(consumer.data.Valid);
    assert(consumer.data.CmdListsCount == producer.data.CmdListsCount);
    assert(consumer.data.CmdListsCount == consumer.data.CmdLists.Size);
    for (int i = 0; i < consumer.data.CmdLists.Size; ++i) {
        assert(consumer.data.CmdLists[i] != nullptr);
    }

    ImGui::DestroyContext(ctx);
    std::printf("[test_imgui_snapshot] passed (CmdListsCount=%d)\n", consumer.data.CmdListsCount);
    return 0;
}
