# negaflow-scanner-sane — Windows adapter
# epson-v500-smoke — Epson Perfection V500 Photo(GT-X770)의 어댑터 경로를 끝까지 돌린다.
#
# 016 패치를 거친 epson2 가 V500 에 대해 내는 모습을 가상 scanimage(`epson-v500`)가 흉내낸다.
#
#   ① Color 에서도 `--color-correction` 이 비활성이다. capability 재조회가 그 값을 실으면
#      scanimage 가 거절하므로, 어댑터는 그 옵션만 빼고 한 번 더 읽어야 한다.
#   ② Infrared 모드는 800/1600/3200 dpi 만 받는다. 6400 dpi 본 스캔의 IR 을 같은 해상도로
#      요청하면 백엔드가 거절한다. 어댑터는 그 모드의 목록을 조회해 3200 으로 읽어야 한다.
#   ③ 3200 dpi IR 은 본 스캔보다 작다(35x19 대 70x50). 어댑터는 본 스캔 격자로 다시 그려
#      같은 크기의 16-bit 회색조 IR 을 돌려주고 그 사실을 경고로 알린다.
#
# 대응 원본: SANEBackendEpsonInfraredPassTests.testV500ReadsInfraredAtASupportedResolutionAndRegridsIt
#
# 필요한 변수: PLUGIN, VSCAN, WORKDIR
#
# SPDX-License-Identifier: GPL-2.0-or-later

cmake_minimum_required(VERSION 3.25)

if(NOT PLUGIN OR NOT VSCAN OR NOT WORKDIR)
    message(FATAL_ERROR "PLUGIN / VSCAN / WORKDIR 이 필요하다.")
endif()

file(REMOVE_RECURSE "${WORKDIR}")
file(MAKE_DIRECTORY "${WORKDIR}")
file(TO_NATIVE_PATH "${WORKDIR}/args.log" ARGLOG)

set(ENV{NEGAFLOW_SCANIMAGE_PATH} "${VSCAN}")
set(ENV{NEGAFLOW_VSCAN_SCENARIO} "epson-v500")
set(ENV{NEGAFLOW_VSCAN_ARGLOG} "${ARGLOG}")

function(expect name)
    if(${ARGN})
        message(STATUS "PASS  ${name}")
    else()
        message(SEND_ERROR "FAIL  ${name}  (${ARGN})")
    endif()
endfunction()

function(count_lines out text)
    set(count 0)
    string(REPLACE "\n" ";" lines "${text}")
    foreach(line IN LISTS lines)
        set(all TRUE)
        foreach(needle IN LISTS ARGN)
            string(FIND "${line}" "${needle}" at)
            if(at EQUAL -1)
                set(all FALSE)
            endif()
        endforeach()
        if(all)
            math(EXPR count "${count} + 1")
        endif()
    endforeach()
    set(${out} ${count} PARENT_SCOPE)
endfunction()

# --- ① detect / capabilities ------------------------------------------------

execute_process(
    COMMAND "${PLUGIN}" detect
    OUTPUT_VARIABLE detect_out
    RESULT_VARIABLE detect_code)
expect("detect 가 성공한다" detect_code EQUAL 0)
string(FIND "${detect_out}" "\"displayName\":\"Epson GT-X770\"" found_display)
expect("V500 Photo 를 GT-X770 으로 낸다" found_display GREATER -1)

execute_process(
    COMMAND "${PLUGIN}" capabilities "sane-epson2:usbscan:091"
    OUTPUT_VARIABLE caps_out
    ERROR_VARIABLE caps_err
    RESULT_VARIABLE caps_code)
if(NOT caps_code EQUAL 0)
    message(FATAL_ERROR "capabilities 가 ${caps_code} 로 끝났다.\nstderr: ${caps_err}\n${caps_out}")
endif()

file(READ "${ARGLOG}" caps_args)
count_lines(redump_with_cc "${caps_args}" "-A " "--source Transparency Unit" "--color-correction")
count_lines(redump_total "${caps_args}" "-A " "--source Transparency Unit" "--mode Color")
expect("color-correction 을 실은 재조회가 거절된 뒤" redump_with_cc GREATER 0)
math(EXPR redump_without_cc "${redump_total} - ${redump_with_cc}")
expect("그 옵션만 빼고 다시 읽는다" redump_without_cc GREATER 0)

string(FIND "${caps_out}" "\"supportsInfrared\":true" found_ir)
expect("Infrared 모드를 적외선 채널로 인식한다" found_ir GREATER -1)
string(FIND "${caps_out}" "\"bitDepths\":[8,16]" found_depths)
expect("재조회로 8/16 비트를 읽는다" found_depths GREATER -1)

if(NOT caps_out MATCHES "\"capabilityToken\":\"([^\"]+)\"")
    message(FATAL_ERROR "capabilityToken 을 찾지 못했다.\n${caps_out}")
endif()
set(token "${CMAKE_MATCH_1}")

# --- ② 6400 dpi + IR --------------------------------------------------------

file(WRITE "${ARGLOG}" "")
file(TO_NATIVE_PATH "${WORKDIR}/out.tiff" output_path)
string(REPLACE "\\" "\\\\" output_path_json "${output_path}")
set(request "{\"protocolVersion\":2,\
\"requestID\":\"6f9619ff-8b86-d011-b42d-00cf4fc964aa\",\
\"deviceID\":\"sane-epson2:usbscan:091\",\
\"resolutionDPI\":6400,\
\"bitDepth\":16,\
\"colorMode\":\"color\",\
\"filmType\":\"colorNegative\",\
\"preview\":false,\
\"multiExposure\":false,\
\"infrared\":true,\
\"brightnessAdjustment\":0,\
\"contrastAdjustment\":0,\
\"scanArea\":{\"originXMM\":10,\"originYMM\":20,\"widthMM\":36,\"heightMM\":24},\
\"outputRawTIFF\":true,\
\"capabilityToken\":\"${token}\",\
\"outputPath\":\"${output_path_json}\"}")
file(WRITE "${WORKDIR}/request.json" "${request}")

execute_process(
    COMMAND "${PLUGIN}" scan
    INPUT_FILE "${WORKDIR}/request.json"
    OUTPUT_VARIABLE scan_out
    ERROR_VARIABLE scan_err
    RESULT_VARIABLE scan_code)
expect("6400 dpi + IR 스캔이 성공한다" scan_code EQUAL 0)
if(NOT scan_code EQUAL 0)
    message(STATUS "stdout: ${scan_out}\nstderr: ${scan_err}")
endif()

string(FIND "${scan_out}" "\"hasInfrared\":true" found_ir_flag)
expect("IR 채널을 보고한다 (6400 dpi 에서 IR 이 떨어지지 않는다)" found_ir_flag GREATER -1)

file(READ "${ARGLOG}" scan_args)
count_lines(ir_probe "${scan_args}" "-A " "--mode Infrared")
expect("Infrared 모드의 해상도 목록을 조회한다" ir_probe GREATER 0)
count_lines(ir_3200 "${scan_args}" "--mode Infrared" "--resolution 3200")
expect("IR 패스를 3200 dpi 로 읽는다" ir_3200 GREATER 0)
count_lines(ir_6400 "${scan_args}" "--mode Infrared" "--resolution 6400")
expect("IR 패스를 거절될 6400 dpi 로 요청하지 않는다" ir_6400 EQUAL 0)
count_lines(main_6400 "${scan_args}" "--mode Color" "--resolution 6400")
expect("본 스캔은 요청한 6400 dpi 그대로다" main_6400 GREATER 0)

string(FIND "${scan_out}" "Infrared scanned at 35x19 pixels and resampled to 70x50 pixels" found_resample)
expect("IR 을 본 스캔 격자로 다시 그렸다고 알린다" found_resample GREATER -1)

if(scan_out MATCHES "\"irPath\":\"([^\"]+)\"")
    string(REPLACE "\\\\" "/" ir_file "${CMAKE_MATCH_1}")
    expect("IR 파일이 남아 있다" EXISTS "${ir_file}")
else()
    expect("결과가 IR 경로를 알린다" FALSE)
endif()
