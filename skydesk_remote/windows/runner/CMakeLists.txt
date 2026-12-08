cmake_minimum_required(VERSION 3.20)
project(runner LANGUAGES CXX)

# 1. DLL Hedefini Tanımla (skydesk_engine.cpp burada derlenecek)
add_library(skydesk_engine SHARED "skydesk_engine.cpp")

# 2. DLL için gerekli Windows kütüphanelerini bağla
target_link_libraries(skydesk_engine PRIVATE 
    d3d11.lib 
    dxgi.lib 
    avrt.lib 
    ole32.lib
    winmm.lib
)

# 3. Ana Uygulama Target'ı (skydesk_engine.cpp buradan kaldırıldı!)
add_executable(${BINARY_NAME} WIN32
  "flutter_window.cpp"
  "main.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)

apply_standard_settings(${BINARY_NAME})

target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION=\"${FLUTTER_VERSION}\"")
target_compile_definitions(${BINARY_NAME} PRIVATE "NOMINMAX")

# 4. Ana Uygulama kütüphaneleri
target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app)
target_link_libraries(${BINARY_NAME} PRIVATE "dwmapi.lib")
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

add_dependencies(${BINARY_NAME} flutter_assemble)

# 5. KRİTİK ADIM: Derlenen DLL'i .exe'nin yanına kopyala
add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
    "$<TARGET_FILE:skydesk_engine>"
    "$<TARGET_FILE_DIR:${BINARY_NAME}>")