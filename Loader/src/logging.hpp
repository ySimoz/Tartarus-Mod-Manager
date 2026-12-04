#pragma once

namespace hell2modding {

void init_logging();

__attribute__((format(printf, 1, 2)))
void log_fmt(const char* fmt, ...);

}  // namespace hell2modding
