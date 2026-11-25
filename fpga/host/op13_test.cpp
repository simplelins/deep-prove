// op13_fold 板级对拍: 默认 8 配置 (Generic/InitialLookup/InitialTable × half/C)
// 或从 <dir>/configs.txt 读动态配置 (P1 真实 LogUp 层验证: "tag mode cc half")。
// 用法: op13_test <xclbin> [vectors_dir]
#include <xrt/xrt_device.h>
#include <xrt/xrt_kernel.h>
#include <xrt/xrt_bo.h>
#include <algorithm>
#include <cstring>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <unistd.h>
#include <vector>

static std::vector<uint8_t> read_hex_le(const std::string& path, size_t elems) {
    std::ifstream f(path);
    if (!f) throw std::runtime_error("cannot open " + path);
    std::vector<uint8_t> out(elems * 32, 0);
    std::string line;
    size_t i = 0;
    while (std::getline(f, line) && i < elems) {
        if (line.size() < 64) continue;
        for (int byte = 31; byte >= 0; --byte) {
            const char* p = line.c_str() + (31 - byte) * 2;
            out[i * 32 + byte] =
                static_cast<uint8_t>(std::stoul(std::string(p, 2), nullptr, 16));
        }
        ++i;
    }
    if (i != elems) throw std::runtime_error("short file " + path + ": " + std::to_string(i));
    return out;
}

struct Cfg { std::string tag; int mode; int cc; int half; };

int main(int argc, char** argv) {
    if (argc < 2) { std::cerr << "usage: op13_test <xclbin> [vectors_dir]\n"; return 2; }
    std::string vd = (argc >= 3) ? std::string(argv[2]) : std::string("vectors/op13_fold/");
    if (!vd.empty() && vd.back() != '/') vd += '/';
    std::vector<Cfg> cfgs;
    {
        std::ifstream mf(vd + "configs.txt");
        std::string tag;
        int mode = 0, cc = 0, half = 0;
        while (mf >> tag >> mode >> cc >> half) cfgs.push_back({tag, mode, cc, half});
    }
    if (cfgs.empty()) {
        cfgs = {
            {"generic_h4", 0, 1, 4}, {"generic_h8", 0, 1, 8},
            {"ilook_c1_h4", 1, 1, 4}, {"ilook_c4_h4", 1, 4, 4}, {"ilook_c4_h8", 1, 4, 8},
            {"itab_c1_h4", 2, 1, 4}, {"itab_c4_h4", 2, 4, 4}, {"itab_c4_h8", 2, 4, 8},
        };
    }
    size_t MAXH = 8;
    for (auto& c : cfgs) MAXH = std::max(MAXH, static_cast<size_t>(c.half));
    std::cout << "op13_test: " << cfgs.size() << " configs, MAXH=" << MAXH
              << ", vectors=" << vd << "\n";
    try {
        auto dev = xrt::device(0);
        auto uuid = dev.load_xclbin(argv[1]);
        auto krnl = xrt::kernel(dev, uuid, "op13_fold");
        // 14 个常驻 buffer (半区容量按最大 half=8), 每配置重灌
        auto bo_nlo = xrt::bo(dev, MAXH * 32, krnl.group_id(0));
        auto bo_nhi = xrt::bo(dev, MAXH * 32, krnl.group_id(1));
        std::vector<xrt::bo> bo_cl;
        for (int q = 0; q < 8; ++q) bo_cl.push_back(xrt::bo(dev, MAXH * 32, krnl.group_id(2)));
        auto bo_beta = xrt::bo(dev, 32, krnl.group_id(2));
        auto bo_alpha = xrt::bo(dev, MAXH * 32, krnl.group_id(2));
        auto bo_onum = xrt::bo(dev, MAXH * 32, krnl.group_id(2));
        auto bo_oden = xrt::bo(dev, MAXH * 32, krnl.group_id(2));
        auto zero = [](xrt::bo& b, size_t bytes) {
            std::memset(b.map<uint8_t*>(), 0, bytes);
        };
        size_t total_fail = 0;
        for (auto& c : cfgs) {
            const size_t H = c.half, HB = H * 32;
            auto L = [&](const std::string& base) { return read_hex_le(vd + base, H); };
            // num
            auto nlo = (c.mode != 1) ? L("n_lo_" + c.tag + ".hex")
                                     : std::vector<uint8_t>(HB, 0);
            auto nhi = (c.mode != 1) ? L("n_hi_" + c.tag + ".hex")
                                     : std::vector<uint8_t>(HB, 0);
            std::memcpy(bo_nlo.map<uint8_t*>(), nlo.data(), HB);
            std::memcpy(bo_nhi.map<uint8_t*>(), nhi.data(), HB);
            // 列: cc 对 + 余量清零
            for (int j = 0; j < 4; ++j) {
                std::vector<uint8_t> lo(HB, 0), hi(HB, 0);
                if (j < c.cc) {
                    lo = L("d" + std::to_string(j) + "_lo_" + c.tag + ".hex");
                    hi = L("d" + std::to_string(j) + "_hi_" + c.tag + ".hex");
                }
                std::memcpy(bo_cl[2*j].map<uint8_t*>(), lo.data(), HB);
                std::memcpy(bo_cl[2*j+1].map<uint8_t*>(), hi.data(), HB);
            }
            // beta / alpha_pow: mode 0 清零; alpha 只 cc 项
            auto beta = (c.mode != 0) ? read_hex_le(vd + "beta_" + c.tag + ".hex", 1)
                                      : std::vector<uint8_t>(32, 0);
            std::memcpy(bo_beta.map<uint8_t*>(), beta.data(), 32);
            std::vector<uint8_t> alpha(MAXH * 32, 0);
            if (c.mode != 0) {
                auto ap = read_hex_le(vd + "alpha_pow_" + c.tag + ".hex", c.cc);
                std::memcpy(alpha.data(), ap.data(), c.cc * 32);
            }
            std::memcpy(bo_alpha.map<uint8_t*>(), alpha.data(), MAXH * 32);
            // 输出 buffer 清零 (写可见性验证的基线)
            zero(bo_onum, HB); zero(bo_oden, HB);

            bo_nlo.sync(XCL_BO_SYNC_BO_TO_DEVICE, HB, 0);
            bo_nhi.sync(XCL_BO_SYNC_BO_TO_DEVICE, HB, 0);
            for (int q = 0; q < 8; ++q) bo_cl[q].sync(XCL_BO_SYNC_BO_TO_DEVICE, HB, 0);
            bo_beta.sync(XCL_BO_SYNC_BO_TO_DEVICE, 32, 0);
            bo_alpha.sync(XCL_BO_SYNC_BO_TO_DEVICE, MAXH * 32, 0);
            usleep(2000);  // TO_DEVICE 冲刷

            krnl(bo_nlo, bo_nhi, bo_cl[0], bo_cl[1], bo_cl[2], bo_cl[3],
                 bo_cl[4], bo_cl[5], bo_cl[6], bo_cl[7],
                 bo_beta, bo_alpha, bo_onum, bo_oden,
                 static_cast<uint32_t>(H), static_cast<uint32_t>(c.mode),
                 static_cast<uint32_t>(c.cc));
            usleep(100000);  // 写可见性 (板级实证)

            bo_onum.sync(XCL_BO_SYNC_BO_FROM_DEVICE, HB, 0);
            bo_oden.sync(XCL_BO_SYNC_BO_FROM_DEVICE, HB, 0);
            auto exp_n = L("exp_num_" + c.tag + ".hex");
            auto exp_d = L("exp_den_" + c.tag + ".hex");
            auto on = bo_onum.map<uint8_t*>();
            auto od = bo_oden.map<uint8_t*>();
            size_t fail = 0, fb = SIZE_MAX;
            for (size_t q = 0; q < H; ++q) {
                bool gn = std::equal(exp_n.begin() + q * 32, exp_n.begin() + (q + 1) * 32, on + q * 32);
                bool gd = std::equal(exp_d.begin() + q * 32, exp_d.begin() + (q + 1) * 32, od + q * 32);
                if (!(gn && gd)) { ++fail; if (fb == SIZE_MAX) fb = q; }
            }
            std::cout << "[" << c.tag << "] half=" << H << " C=" << c.cc
                      << " pass=" << (H - fail) << " fail=" << fail;
            if (fail) {
                std::cout << " first_bad=" << fb << "\n  exp_num=0x";
                for (int b = 7; b >= 0; --b)
                    std::cout << std::hex << std::setw(2) << std::setfill('0')
                              << (int)exp_n[fb * 32 + b];
                std::cout << "\n  got_num=0x";
                for (int b = 7; b >= 0; --b)
                    std::cout << std::hex << std::setw(2) << std::setfill('0')
                              << (int)on[fb * 32 + b];
                std::cout << std::dec << std::setfill(' ');
            }
            std::cout << "\n";
            total_fail += fail;
        }
        std::cout << (total_fail ? "FAIL" : "ALL PASS") << " total_fail=" << total_fail << "\n";
        return total_fail ? 1 : 0;
    } catch (const std::exception& e) {
        std::cerr << "op13_test: ERROR: " << e.what() << std::endl;
        return 1;
    }
}
