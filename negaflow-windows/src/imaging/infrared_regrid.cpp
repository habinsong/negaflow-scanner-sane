// negaflow-scanner-sane — Windows adapter
// imaging/infrared_regrid — 구현. 설명은 헤더에 있다.
//
// SPDX-License-Identifier: GPL-2.0-or-later

#include "imaging/infrared_regrid.h"

#include <algorithm>
#include <cctype>
#include <cmath>
#include <limits>
#include <string>

namespace negaflow::imaging {

bool needsInfraredRegrid(std::string_view model) {
    std::string normalized;
    normalized.reserve(model.size());
    for (const char c : model) {
        if (c == ' ') continue;
        normalized.push_back(static_cast<char>(std::toupper(static_cast<unsigned char>(c))));
    }
    return normalized.find("GT-X770") != std::string::npos ||
           normalized.find("V500") != std::string::npos;
}

std::optional<int> infraredFallbackDPI(int requested, std::span<const int> available) {
    if (available.empty()) return std::nullopt;
    if (std::find(available.begin(), available.end(), requested) != available.end()) {
        return std::nullopt;
    }
    std::optional<int> below;
    for (const int dpi : available) {
        if (dpi < requested && (!below || dpi > *below)) below = dpi;
    }
    if (below) return below;
    return *std::min_element(available.begin(), available.end());
}

std::pair<double, double> weightedLine(std::span<const double> x,
                                       std::span<const double> y,
                                       std::span<const double> w) {
    double sw = 0;
    for (const double v : w) sw += v;
    double sxw = 0;
    double syw = 0;
    for (std::size_t i = 0; i < x.size(); ++i) sxw += x[i] * w[i];
    for (std::size_t i = 0; i < y.size(); ++i) syw += y[i] * w[i];
    const double mx = sxw / sw;
    const double my = syw / sw;
    double sxx = 0;
    double sxy = 0;
    for (std::size_t i = 0; i < x.size(); ++i) {
        sxx += w[i] * (x[i] - mx) * (x[i] - mx);
        sxy += w[i] * (x[i] - mx) * (y[i] - my);
    }
    const double slope = sxx > 0 ? sxy / sxx : 0;
    return {my - slope * mx, slope};
}

double robustSigma(std::span<const float> values) {
    if (values.empty()) return 0;
    const std::size_t step = std::max<std::size_t>(1, values.size() / 200'000);
    std::vector<float> sample;
    sample.reserve(values.size() / step + 1);
    for (std::size_t i = 0; i < values.size(); i += step) sample.push_back(values[i]);
    std::sort(sample.begin(), sample.end());
    const float median = sample[sample.size() / 2];
    std::vector<float> deviations(sample.size());
    for (std::size_t i = 0; i < sample.size(); ++i) deviations[i] = std::fabs(sample[i] - median);
    std::sort(deviations.begin(), deviations.end());
    return 1.4826 * static_cast<double>(deviations[deviations.size() / 2]);
}

std::vector<float> boxMean(std::span<const float> a, int w, int h, int r) {
    const double window = static_cast<double>(2 * r + 1);
    const auto at = [](int row, int x) { return static_cast<std::size_t>(row) + static_cast<std::size_t>(x); };
    std::vector<float> tmp(static_cast<std::size_t>(w) * h, 0.0f);
    for (int y = 0; y < h; ++y) {
        const int row = y * w;
        double sum = 0;
        for (int i = -r; i <= r; ++i) sum += static_cast<double>(a[at(row, std::min(std::max(i, 0), w - 1))]);
        for (int x = 0; x < w; ++x) {
            tmp[at(row, x)] = static_cast<float>(sum / window);
            sum += static_cast<double>(a[at(row, std::min(x + r + 1, w - 1))]) -
                   static_cast<double>(a[at(row, std::max(x - r, 0))]);
        }
    }
    std::vector<float> out(static_cast<std::size_t>(w) * h, 0.0f);
    std::vector<double> column(static_cast<std::size_t>(w), 0.0);
    for (int i = -r; i <= r; ++i) {
        const int yy = std::min(std::max(i, 0), h - 1);
        for (int x = 0; x < w; ++x) column[x] += static_cast<double>(tmp[at(yy * w, x)]);
    }
    for (int y = 0; y < h; ++y) {
        for (int x = 0; x < w; ++x) out[at(y * w, x)] = static_cast<float>(column[x] / window);
        const int add = std::min(y + r + 1, h - 1);
        const int sub = std::max(y - r, 0);
        for (int x = 0; x < w; ++x) {
            column[x] += static_cast<double>(tmp[at(add * w, x)]) - static_cast<double>(tmp[at(sub * w, x)]);
        }
    }
    return out;
}

int registrationAnalysisFactor(int colorWidth, int colorHeight) noexcept {
    return std::max(1, (std::max(colorWidth, colorHeight) + 4599) / 4600);
}

std::optional<InfraredRegistration> estimateInfraredRegistration(const GrayImage& color,
                                                                 int factor,
                                                                 const GrayImage& infrared,
                                                                 int minPointsPerBand,
                                                                 double minScore) {
    const int aw = color.width;
    const int ah = color.height;
    const int iw = infrared.width;
    const int ih = infrared.height;
    if (aw <= 0 || ah <= 0 || iw <= 0 || ih <= 0 || factor < 1) return std::nullopt;

    // 컬러 휘도의 국소 평균에서 벗어난 정도(먼지는 음수로 나온다)를 표준편차로 나눈다.
    const std::vector<float> mean = boxMean(color.pixels, aw, ah, std::max(4, 12 / factor));
    std::vector<float> residual(color.pixels.size(), 0.0f);
    double sum = 0;
    double sumSquares = 0;
    for (std::size_t i = 0; i < residual.size(); ++i) {
        const float r = color.pixels[i] - mean[i];
        residual[i] = r;
        sum += static_cast<double>(r);
        sumSquares += static_cast<double>(r) * static_cast<double>(r);
    }
    const double n = static_cast<double>(residual.size());
    const double sd = std::sqrt(sumSquares / n - (sum / n) * (sum / n));
    if (!(sd > 0)) return std::nullopt;
    const float inverseSD = static_cast<float>(1 / sd);

    // IR 먼지 지도: 국소 평균보다 어두운 정도가 로버스트 표준편차의 4 배를 넘는 픽셀.
    const std::vector<float> irMean = boxMean(infrared.pixels, iw, ih, 7);
    std::vector<float> dust(infrared.pixels.size(), 0.0f);
    for (std::size_t i = 0; i < dust.size(); ++i) dust[i] = irMean[i] - infrared.pixels[i];
    const double robust = robustSigma(dust);
    if (!(robust > 0)) return std::nullopt;
    const float threshold = static_cast<float>(4 * robust);

    struct Point {
        double y;
        int dy;
        int dx;
        double score;
    };
    constexpr int bands = 8;
    const int rangeY = (30 + factor - 1) / factor;
    const int rangeX = (14 + factor - 1) / factor;
    std::vector<Point> points;
    for (int band = 0; band < bands; ++band) {
        const int y0 = band * ah / bands;
        const int y1 = (band + 1) * ah / bands;
        std::vector<int> ys;
        std::vector<int> xs;
        for (int iy = 0; iy < ih; ++iy) {
            const int cy = std::min(
                ah - 1, static_cast<int>((static_cast<double>(iy) + 0.5) * static_cast<double>(ah) /
                                         static_cast<double>(ih)));
            if (cy < y0 || cy >= y1) continue;
            for (int ix = 0; ix < iw; ++ix) {
                if (!(dust[static_cast<std::size_t>(iy) * iw + ix] > threshold)) continue;
                ys.push_back(cy);
                xs.push_back(std::min(
                    aw - 1, static_cast<int>((static_cast<double>(ix) + 0.5) * static_cast<double>(aw) /
                                             static_cast<double>(iw))));
            }
        }
        if (static_cast<int>(ys.size()) < minPointsPerBand) continue;
        // 점이 많으면 일정 간격으로 줄인다.
        const std::size_t stride = std::max<std::size_t>(1, ys.size() / 3000);
        double bestScore = std::numeric_limits<double>::infinity();
        int bestDy = 0;
        int bestDx = 0;
        for (int dy = -rangeY; dy <= rangeY; ++dy) {
            for (int dx = -rangeX; dx <= rangeX; ++dx) {
                double total = 0;
                int count = 0;
                for (std::size_t k = 0; k < ys.size(); k += stride) {
                    const int sy = ys[k] - dy;
                    const int sx = xs[k] - dx;
                    if (sy >= 0 && sy < ah && sx >= 0 && sx < aw) {
                        total += static_cast<double>(residual[static_cast<std::size_t>(sy) * aw + sx] * inverseSD);
                        count += 1;
                    }
                }
                if (count >= 20) {
                    const double score = total / static_cast<double>(count);
                    if (score < bestScore) {
                        bestScore = score;
                        bestDy = dy;
                        bestDx = dx;
                    }
                }
            }
        }
        if (bestScore < minScore) {
            points.push_back({(static_cast<double>(y0 + y1) / 2) * static_cast<double>(factor),
                              bestDy * factor, bestDx * factor, bestScore});
        }
    }
    if (points.empty()) return std::nullopt;
    if (points.size() == 1) {
        return InfraredRegistration{static_cast<double>(points[0].dy), 0,
                                    static_cast<double>(points[0].dx), 0};
    }
    std::vector<double> rows;
    std::vector<double> dys;
    std::vector<double> dxs;
    std::vector<double> weights;
    for (const Point& p : points) {
        rows.push_back(p.y);
        dys.push_back(static_cast<double>(p.dy));
        dxs.push_back(static_cast<double>(p.dx));
        weights.push_back(-p.score);
    }
    const auto [dyIntercept, dySlope] = weightedLine(rows, dys, weights);
    const auto [dxIntercept, dxSlope] = weightedLine(rows, dxs, weights);
    return InfraredRegistration{dyIntercept, dySlope, dxIntercept, dxSlope};
}

namespace {

// (u, v) 는 IR 원본의 연속 좌표다. 픽셀 i 가 [i, i+1) 을 덮는다. 가장자리는 복제한다.
float bilinear(const GrayImage& image, double u, double v) {
    const double fx = u - 0.5;
    const double fy = v - 0.5;
    const double flx = std::floor(fx);
    const double fly = std::floor(fy);
    const double tx = fx - flx;
    const double ty = fy - fly;
    const auto clampX = [&](double c) { return std::min(std::max(static_cast<int>(c), 0), image.width - 1); };
    const auto clampY = [&](double c) { return std::min(std::max(static_cast<int>(c), 0), image.height - 1); };
    const int x0 = clampX(flx);
    const int x1 = clampX(flx + 1);
    const int y0 = clampY(fly);
    const int y1 = clampY(fly + 1);
    const auto px = [&](int x, int y) {
        return static_cast<double>(image.pixels[static_cast<std::size_t>(y) * image.width + x]);
    };
    const double top = px(x0, y0) * (1 - tx) + px(x1, y0) * tx;
    const double bottom = px(x0, y1) * (1 - tx) + px(x1, y1) * tx;
    return static_cast<float>(top * (1 - ty) + bottom * ty);
}

}  // namespace

std::vector<std::uint16_t> resampleInfrared(const GrayImage& infrared,
                                            int width,
                                            int height,
                                            const std::optional<InfraredRegistration>& registration) {
    std::vector<std::uint16_t> out(static_cast<std::size_t>(width) * height, 65535);
    if (width <= 0 || height <= 0 || infrared.width <= 0 || infrared.height <= 0) return out;
    const double scaleX = static_cast<double>(infrared.width) / static_cast<double>(width);
    const double scaleY = static_cast<double>(infrared.height) / static_cast<double>(height);
    for (int yo = 0; yo < height; ++yo) {
        for (int xo = 0; xo < width; ++xo) {
            // 출력(컬러 격자) 픽셀 중심이 IR 의 어느 점에서 왔는가.
            // 정방향: IR 행 Yi 의 내용은 (x - dx(Yi), Yi - dy(Yi)) 로 간다. 그 역이다.
            double yi = yo + 0.5;
            double xi = xo + 0.5;
            if (registration) {
                const double denominator = 1 - registration->dyPerRow;
                if (denominator == 0) continue;
                yi = (yo + 0.5 + registration->dy0) / denominator;
                xi = xo + 0.5 + registration->dx0 + registration->dxPerRow * yi;
                if (xi < 0 || xi > width || yi < 0 || yi > height) continue;  // 흰색 그대로
            }
            const double value = bilinear(infrared, xi * scaleX, yi * scaleY);
            const double rounded = std::floor(value + 0.5);
            out[static_cast<std::size_t>(yo) * width + xo] =
                static_cast<std::uint16_t>(std::min(std::max(rounded, 0.0), 65535.0));
        }
    }
    return out;
}

}  // namespace negaflow::imaging
