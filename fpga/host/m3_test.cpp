// M3 上板对拍 host 程序 (OP-05 MLE-MAC + OP-06 fixlow)
// 用法: m3_test <xclbin> [mac|fixlow|all]   (默认 all)
//   加载 xclbin →
//   MAC:    6 组配置 (n_vars ∈ {4,16} × k ∈ {1,2,4}): 读 vectors/op05_mle_mac/
//           eq_n{n}_k{k}.hex + f{j}_... + expect_n{n}_k{k}.hex → HBM →
//           op05_mle_mac kernel → 输出标量 (32B LE) 与 expect 逐位比对
//   fixlow: n ∈ {4,16} 各跑 3 轮折叠链 (z→z1→z2→z3, r=r0/r1/r2, 每轮输出
//           作为下轮输入), 与 vectors/op06_fixlow/z{1,2,3}_n{n}.hex 逐位比对
// 退出码: 0=全过, 1=失败
//
// 语义约定 (与 fpga/docs/ARCH_OP05_M3.md / vectors/gen_vectors_m3.py 一致):
//   - 向量文件: 纯 hex, MSB-first, 64 字符/行, 值为 256-bit 整数
//   - 32B 存储: little-endian 字节序 (与 CPU 一致)
//   - MAC golden = 对存储值裸模乘累加 (S = Σ eq·Πf); RTL 端经 k 次 REDC
//     归一化, 输出与 golden 直接可比 (无需 host 侧换算)
//   - fixlow golden = 裸域折叠 z'[i] = z[2i] + r·(z[2i+1] − z[2i]); 核内
//     两级 fr_mul_mont 抵消 R 因子, 输出为裸域语义, 直接可比
//   - op05 arg 序 (XML id): eq, mle0..mle7, n_vars, k, out
//     未用 mle 槽 (j >= k) 传 dummy bo (RTL 侧 rem=0 不访存)
//   - op06 arg 序 (XML id): in_addr, out_addr, r_addr, n_vars
#include <xrt/xrt_device.h>
#include <xrt/xrt_bo.h>
#include <xrt/xrt_kernel.h>
#include <cstdint>
#include <fstream>
#include <unistd.h>
#include <iomanip>
#include <iostream>
#include <map>
#include <sstream>
#include <string>
#include <vector>

namespace {

constexpr size_t ELEM_BYTES = 32;

// 读 hex 向量文件 → 32B LE 字节流 (max_lines: 最多读几行, 0 = 不限)
std::vector<uint8_t> read_hex_le(const std::string& path, size_t max_lines = 0) {
    std::ifstream f(path);
    if (!f) throw std::runtime_error("cannot open " + path);
    std::vector<uint8_t> out;
    std::string line;
    while (std::getline(f, line)) {
        if (line.size() < 64) continue;
        // 64 hex chars (MSB-first) → 32 bytes LE (按位写, 2026-11-19 修复 BE bug)
        size_t base = out.size();
        out.resize(base + 32);
        for (int byte = 31; byte >= 0; --byte) {
            const char* pair = line.c_str() + (31 - byte) * 2;
            out[base + byte] = static_cast<uint8_t>(std::stoul(std::string(pair, 2), nullptr, 16));
        }
        if (max_lines && out.size() >= max_lines * ELEM_BYTES) break;
    }
    if (out.empty()) throw std::runtime_error("empty vector file " + path);
    return out;
}

void print_be(const uint8_t* p) {
    for (int b = 31; b >= 0; --b)
        std::cout << std::hex << std::setw(2) << std::setfill('0')
                  << static_cast<int>(p[b]);
    std::cout << std::dec << std::setfill(' ');
}

// 比对 n 个 32B 元素, 失败时打印首个不一致处
size_t compare_and_report(const std::string& tag, size_t n_elems,
                          const std::vector<uint8_t>& expect, const uint8_t* got) {
    size_t fail = 0, first_bad = SIZE_MAX;
    for (size_t i = 0; i < n_elems; ++i) {
        if (!std::equal(expect.begin() + i * 32, expect.begin() + (i + 1) * 32,
                        got + i * 32)) {
            ++fail;
            if (first_bad == SIZE_MAX) first_bad = i;
        }
    }
    std::cout << "[" << tag << "] n=" << n_elems
              << " pass=" << (n_elems - fail) << " fail=" << fail;
    if (fail) {
        std::cout << " first_bad=" << first_bad << "\n  expect=0x";
        print_be(expect.data() + first_bad * 32);
        std::cout << "\n  got   =0x";
        print_be(got + first_bad * 32);
    }
    std::cout << std::endl;
    return fail;
}

// ---------------------------------------------------------------- MAC 部分
int run_mac(xrt::device& device, const xrt::uuid& uuid) {
    const std::string vec_dir = "vectors/op05_mle_mac/";
    struct MacCfg { int n_vars; int k; };
    const std::vector<MacCfg> cfgs = {{4, 1}, {4, 2}, {4, 4},
                                      {16, 1}, {16, 2}, {16, 4}};

    auto kernel = xrt::kernel(device, uuid, "op05_mle_mac");
        usleep(1000);  // 写可见性: done=写接收时刻, 读回需间隔 (2026-11-19 板级实证)

    // 未用 mle 槽的 dummy bo (按 group id 复用; RTL 侧该槽 rem=0 不访存)
    std::map<int, xrt::bo> dummies;
    auto get_dummy = [&](int gid) -> xrt::bo {
        auto it = dummies.find(gid);
        if (it == dummies.end())
            it = dummies.emplace(gid, xrt::bo(device, ELEM_BYTES, gid)).first;
        return it->second;
    };

    size_t total_fail = 0;
    for (const auto& cfg : cfgs) {
        const size_t size = size_t(1) << cfg.n_vars;
        const std::string tag = "n" + std::to_string(cfg.n_vars) +
                                "_k" + std::to_string(cfg.k);
        try {
            auto eq_data = read_hex_le(vec_dir + "eq_" + tag + ".hex");
            std::vector<std::vector<uint8_t>> f_data(cfg.k);
            for (int j = 0; j < cfg.k; ++j)
                f_data[j] = read_hex_le(vec_dir + "f" + std::to_string(j) +
                                        "_" + tag + ".hex");
            auto expect = read_hex_le(vec_dir + "expect_" + tag + ".hex", 1);
            if (expect.size() != ELEM_BYTES)
                throw std::runtime_error("expect file must have exactly 1 line");
            if (eq_data.size() != size * ELEM_BYTES)
                throw std::runtime_error("eq file size mismatch");

            auto bo_eq = xrt::bo(device, size * ELEM_BYTES, kernel.group_id(0));
            std::vector<xrt::bo> bo_f;
            for (int j = 0; j < 8; ++j) {
                if (j < cfg.k)
                    bo_f.push_back(xrt::bo(device, size * ELEM_BYTES,
                                           kernel.group_id(1 + j)));
                else
                    bo_f.push_back(get_dummy(kernel.group_id(1 + j)));
            }
            auto bo_out = xrt::bo(device, ELEM_BYTES, kernel.group_id(11));

            {  // 写入 device
                auto em = bo_eq.map<uint8_t*>();
                std::copy(eq_data.begin(), eq_data.end(), em);
                for (int j = 0; j < cfg.k; ++j) {
                    auto fm = bo_f[j].map<uint8_t*>();
                    std::copy(f_data[j].begin(), f_data[j].end(), fm);
                }
            }
            bo_eq.sync(XCL_BO_SYNC_BO_TO_DEVICE, size * ELEM_BYTES, 0);
        usleep(2000);  // TO_DEVICE 冲刷: 不同 master 间无顺序保证, start 前必须等写落地 (板级实证)
            for (int j = 0; j < cfg.k; ++j)
                bo_f[j].sync(XCL_BO_SYNC_BO_TO_DEVICE, size * ELEM_BYTES, 0);
        usleep(2000);  // TO_DEVICE 冲刷: 不同 master 间无顺序保证, start 前必须等写落地 (板级实证)

            // arg 序 = XML id 序: eq, mle0..mle7, n_vars, k, out
            kernel(bo_eq, bo_f[0], bo_f[1], bo_f[2], bo_f[3],
                   bo_f[4], bo_f[5], bo_f[6], bo_f[7],
                   static_cast<uint32_t>(cfg.n_vars),
                   static_cast<uint32_t>(cfg.k), bo_out);
            usleep(100000);  // 写可见性: done=写接收时刻, NOC 冲刷需间隔 (板级实证 100µs 起)

            bo_out.sync(XCL_BO_SYNC_BO_FROM_DEVICE, ELEM_BYTES, 0);
            auto om = bo_out.map<uint8_t*>();
            total_fail += compare_and_report("mac " + tag, 1, expect, om);
        } catch (const std::exception& e) {
            std::cerr << "[mac " << tag << "] ERROR: " << e.what() << std::endl;
            ++total_fail;
        }
    }
    return total_fail ? 1 : 0;
}

// -------------------------------------------------------------- fixlow 部分
int run_fixlow(xrt::device& device, const xrt::uuid& uuid) {
    const std::string vec_dir = "vectors/op06_fixlow/";

    auto kernel = xrt::kernel(device, uuid, "op06_fixlow");
        usleep(1000);  // 写可见性: done=写接收时刻, 读回需间隔 (2026-11-19 板级实证)

    size_t total_fail = 0;
    for (int n_vars : {4, 16}) {
        const size_t size = size_t(1) << n_vars;
        const std::string tag = "n" + std::to_string(n_vars);
        try {
            auto z_data = read_hex_le(vec_dir + "z_" + tag + ".hex");
            if (z_data.size() != size * ELEM_BYTES)
                throw std::runtime_error("z file size mismatch");
            std::vector<std::vector<uint8_t>> r_data(3), exp_data(3);
            for (int r = 0; r < 3; ++r) {
                r_data[r] = read_hex_le(vec_dir + "r" + std::to_string(r) +
                                        "_" + tag + ".hex", 1);
                if (r_data[r].size() != ELEM_BYTES)
                    throw std::runtime_error("r file must have exactly 1 line");
                size_t esz = (size >> (r + 1)) * ELEM_BYTES;
                exp_data[r] = read_hex_le(vec_dir + "z" + std::to_string(r + 1) +
                                          "_" + tag + ".hex");
                if (exp_data[r].size() != esz)
                    throw std::runtime_error("z" + std::to_string(r + 1) +
                                             " file size mismatch");
            }

            auto bo_in = xrt::bo(device, size * ELEM_BYTES, kernel.group_id(0));
            auto bo_out = xrt::bo(device, size / 2 * ELEM_BYTES,
                                  kernel.group_id(1));
            auto bo_r = xrt::bo(device, ELEM_BYTES, kernel.group_id(2));

            // 3 轮折叠链: z --r0--> z1 --r1--> z2 --r2--> z3
            // 每轮输入 = 上一轮设备回读数据 (验证链式语义); 长度逐轮减半
            std::vector<uint8_t> cur = z_data;
            size_t cur_elems = size;
            for (int round = 0; round < 3; ++round) {
                auto im = bo_in.map<uint8_t*>();
                std::copy(cur.begin(), cur.end(), im);
                auto rm = bo_r.map<uint8_t*>();
                std::copy(r_data[round].begin(), r_data[round].end(), rm);
                bo_in.sync(XCL_BO_SYNC_BO_TO_DEVICE, cur_elems * ELEM_BYTES, 0);
        usleep(2000);  // TO_DEVICE 冲刷: 不同 master 间无顺序保证, start 前必须等写落地 (板级实证)
                bo_r.sync(XCL_BO_SYNC_BO_TO_DEVICE, ELEM_BYTES, 0);
        usleep(2000);  // TO_DEVICE 冲刷: 不同 master 间无顺序保证, start 前必须等写落地 (板级实证)

                kernel(bo_in, bo_out, bo_r,
                       static_cast<uint32_t>(n_vars - round));
                usleep(100000);  // 写可见性 (板级实证)

                const size_t out_elems = cur_elems / 2;
                bo_out.sync(XCL_BO_SYNC_BO_FROM_DEVICE,
                            out_elems * ELEM_BYTES, 0);
                auto om = bo_out.map<uint8_t*>();

                std::ostringstream otag;
                otag << "fixlow " << tag << " round" << (round + 1)
                     << " (r=r" << round << ")";
                size_t fail = compare_and_report(otag.str(), out_elems,
                                                 exp_data[round], om);

                // 下轮输入: 本轮设备回读数据 (若本轮 fail, 下轮大概率连带 fail)
                cur.assign(om, om + out_elems * ELEM_BYTES);
                cur_elems = out_elems;
                total_fail += fail;
            }
        } catch (const std::exception& e) {
            std::cerr << "[fixlow " << tag << "] ERROR: " << e.what() << std::endl;
            total_fail += 3;  // 链上 3 轮全记失败
        }
    }
    return total_fail ? 1 : 0;
}

}  // namespace

int main(int argc, char** argv) {
    if (argc < 2) {
        std::cerr << "usage: m3_test <xclbin> [mac|fixlow|all]\n";
        return 2;
    }
    const char* xclbin_path = argv[1];
    const std::string what = (argc > 2) ? argv[2] : "all";

    try {
        auto device = xrt::device(0);
        std::cout << "device: " << device.get_info<xrt::info::device::name>()
                  << std::endl;
        auto uuid = device.load_xclbin(xclbin_path);

        int rc = 0;
        if (what == "mac" || what == "all") rc |= run_mac(device, uuid);
        if (what == "fixlow" || what == "all") rc |= run_fixlow(device, uuid);
        if (what != "mac" && what != "fixlow" && what != "all") {
            std::cerr << "m3_test: unknown mode '" << what << "'\n";
            return 2;
        }
        std::cout << (rc ? "FAIL" : "ALL PASS") << std::endl;
        return rc;
    } catch (const std::exception& e) {
        std::cerr << "m3_test: ERROR: " << e.what() << std::endl;
        return 1;
    }
}
