// negaflow-scanner-sane — Windows adapter
// imaging/infrared_regrid — Epson Perfection V500 Photo 의 IR 패스를 본 스캔 격자에 맞춘다.
//
// 이식 원본:
//   Sources/SANEPluginCore/SANEBackend+InfraredResolution.swift
//     (needsInfraredRegrid, infraredFallbackDPI, resampleGray16TIFF)
//   Sources/SANEPluginCore/SANEBackend+InfraredRegistration.swift
//     (InfraredRegistration, estimateInfraredRegistration, weightedLine, robustSigma, boxMean)
//
// V500 Photo(`GT-X770`)의 IR 패스는 Epson 인터프리터를 거쳐 800/1600/3200(x2400) dpi 로만
// 읽히고, 같은 해상도에서도 컬러 패스와 몇 픽셀 어긋난다. 이 기종에만 IR 을 다른 해상도로 읽어
// 본 스캔 크기로 되돌리고 먼지로 잰 만큼 옮긴다. 다른 장치에는 아무것도 하지 않는다.
//
// weightedLine / robustSigma / boxMean / infraredFallbackDPI / needsInfraredRegrid 는 순수
// 함수이고 연산 순서까지 Swift 와 같다 — parity 하네스가 대조한다. 이미지 축소와 재샘플링의
// 보간은 macOS 가 CoreGraphics 를 쓰므로 비트 단위로 같지 않다. 기하(어디로 옮기는가)는 같다.
//
// 이 헤더는 <windows.h> 도 libtiff 도 포함하지 않는다.
//
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <cstdint>
#include <optional>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

namespace negaflow::imaging {

/// IR 패스와 컬러 패스의 어긋남. 컬러 격자 픽셀 단위이고, IR 내용이 컬러보다
/// 아래·오른쪽으로 밀려 있으면 양수다. 행 y 에서의 이동 = 상수 + 기울기 * y.
struct InfraredRegistration {
    double dy0 = 0;
    double dyPerRow = 0;
    double dx0 = 0;
    double dxPerRow = 0;

    [[nodiscard]] std::pair<double, double> shift(double y) const noexcept {
        return {dy0 + dyPerRow * y, dx0 + dxPerRow * y};
    }

    friend bool operator==(const InfraredRegistration&, const InfraredRegistration&) = default;
};

/// 회색조 Float 이미지. 값은 16-bit 정수 눈금(0…65535)이다.
struct GrayImage {
    std::vector<float> pixels;
    int width = 0;
    int height = 0;
};

/// IR 패스를 본 스캔 격자에 맞춰 다시 그려야 하는 장치인가 — Epson V500 Photo 하나.
/// 대응 원본: `SANEBackend.needsInfraredRegrid`
[[nodiscard]] bool needsInfraredRegrid(std::string_view model);

/// 요청 해상도가 목록에 없을 때 IR 패스에 쓸 해상도. 목록에 있으면 nullopt.
/// 요청 이하에서 가장 큰 값, 없으면 가장 작은 값.
[[nodiscard]] std::optional<int> infraredFallbackDPI(int requested, std::span<const int> available);

/// 가중 최소제곱 직선 y = a + b x. (a, b) 를 돌려준다.
[[nodiscard]] std::pair<double, double> weightedLine(std::span<const double> x,
                                                     std::span<const double> y,
                                                     std::span<const double> w);

/// 중앙값 절대편차로 구한 표준편차 추정치.
[[nodiscard]] double robustSigma(std::span<const float> values);

/// 가장자리를 복제하는 상자 평균(반지름 r).
[[nodiscard]] std::vector<float> boxMean(std::span<const float> a, int width, int height, int radius);

/// 분석용 축소 배율. 긴 변이 4600 픽셀을 넘지 않게 한다.
[[nodiscard]] int registrationAnalysisFactor(int colorWidth, int colorHeight) noexcept;

/// 먼지로 IR 과 컬러의 어긋남을 잰다. 믿을 만큼 먼지가 없으면 nullopt.
///
/// `color` 는 컬러 스캔의 휘도를 `factor` 배 줄인 것, `infrared` 는 IR 패스 원본이다.
[[nodiscard]] std::optional<InfraredRegistration> estimateInfraredRegistration(
    const GrayImage& color,
    int factor,
    const GrayImage& infrared,
    int minPointsPerBand = 300,
    double minScore = -0.3);

/// IR 을 `width` x `height` 로 다시 그린다. `registration` 이 있으면 그만큼 위·왼쪽으로 옮기고
/// 비는 가장자리는 흰색(먼지 없음)으로 채운다. 결과는 16-bit 회색조다.
[[nodiscard]] std::vector<std::uint16_t> resampleInfrared(
    const GrayImage& infrared,
    int width,
    int height,
    const std::optional<InfraredRegistration>& registration);

}  // namespace negaflow::imaging
