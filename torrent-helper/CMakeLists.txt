cmake_minimum_required(VERSION 3.20)
project(holen_torrentd CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

find_package(PkgConfig REQUIRED)
pkg_check_modules(LIBTORRENT REQUIRED libtorrent-rasterbar)
find_package(Threads REQUIRED)

add_executable(holen-torrentd main.cpp)
target_include_directories(holen-torrentd PRIVATE ${LIBTORRENT_INCLUDE_DIRS})
# Homebrew's libtorrent pkg-config does not advertise the Boost header dir.
foreach(extra_include_dir /opt/homebrew/include /usr/local/include)
    if(EXISTS ${extra_include_dir}/boost/config.hpp)
        target_include_directories(holen-torrentd PRIVATE ${extra_include_dir})
    endif()
endforeach()
target_link_directories(holen-torrentd PRIVATE ${LIBTORRENT_LIBRARY_DIRS})
target_link_libraries(holen-torrentd PRIVATE ${LIBTORRENT_LIBRARIES} Threads::Threads)
target_compile_options(holen-torrentd PRIVATE -O2 -Wall ${LIBTORRENT_CFLAGS_OTHER})

# Bundled libraries live in Contents/Frameworks next to Contents/Helpers.
set_target_properties(holen-torrentd PROPERTIES
    MACOSX_RPATH TRUE
    BUILD_RPATH "@loader_path/../Frameworks"
    INSTALL_RPATH "@loader_path/../Frameworks")
