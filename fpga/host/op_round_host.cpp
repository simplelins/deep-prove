// op_round_host -- M4 桥 FPGA host 进程 (op07_round sumcheck 轮消息 kernel)
//
// 与 Rust prover (zkml fpga_bridge.rs) 的文件握手协议:
//   <bridge_dir>/round_<seq>/      CPU 每轮创建; task.txt 最后 rename 出现
//     task.txt       任务单 (见下方格式); host 轮询到它才开始执行
//     sched_b<b>.bin batch b 调度表: 2*M 个 32B word (LE) —
//                    word 2m = C_m (裸模标量, CPU 已按 R^{-t_m} 缩放),
//                    word 2m+1 = {t(8b), pid0..pid5(8b each)} 打包 u64 (LE)
//     tables/t<j>.bin 表槽文件: 2^nvars 个 32B LE (Montgomery 域存储词)
//     result_b<b>.bin host 写回: D+1 个 32B LE (裸模域轮消息求值 g(0..D))
//     done.txt       host 最后写 (rename 原子出现): "OK" 或 "ERROR <msg>"
//   <bridge_dir>/quit.txt          CPU 请求退出
//   <bridge_dir>/host_ready.txt    host xclbin 加载完成后写
//
// task.txt 格式 (行分隔, # 开头为注释):
//   nvars <n>            本轮表长 = 2^n (n = 本轮变量数, 1..63)
//   max_degree <D>       轮消息 = D+1 个求值 (D ≤ 6)
//   batch <b> num_mono <M> sched <file> out <file>   (M ≤ 8)
//   tbl <slot> <file>    slot 0..7 → 表文件 (batch 行后跟 k 行)
//
// 板级实证约定 (docs/ARCH_OP01_M2.md §5, 全部沿用):
//   - TO_DEVICE sync 后 usleep(2000): 不同 master 写落地顺序无保证
//   - kernel() 后 usleep(100000) 再 FROM_DEVICE: done=写接收时刻, NOC 冲刷竞速
//   - ap_ctrl_hs: S_DONE 态接受 start (连续 run); 同 xclbin 重载不复位
//
// hw_emu: XCL_EMULATION_MODE=hw_emu 时 XRT 用 xsim 跑 RTL; host 进程 CWD
//   必须含 emconfig.json (emconfigutil 产物)。本进程不切换 CWD, 由调用方保证。
//
// 用法: op_round_host <xclbin> <bridge_dir>
// 退出: quit.txt / 父进程死亡 / 致命错误 (退出码 0/0/1)
#include <xrt/xrt_device.h>
#include <xrt/xrt_bo.h>
#include <xrt/xrt_kernel.h>
#include <unistd.h>

#include <cstdint>
#include <cstdio>
#include <fstream>
#include <filesystem>
#include <iostream>
#include <map>
#include <sstream>
#include <string>
#include <vector>

namespace {

namespace fs = std::filesystem;

constexpr size_t ELEM_BYTES = 32;
constexpr size_t SCHED_WORDS = 16;   // 2*M, M ≤ 8
constexpr size_t OUT_WORDS = 7;      // D+1 ≤ 7

struct BatchSpec {
    int id = 0;
    uint32_t num_mono = 0;
    std::string sched;
    std::string out;
    std::vector<std::string> tbl;   // slot 0..7 文件 (不足 8 个 = 未用槽)
};

struct RoundTask {
    uint32_t nvars = 0;
    uint32_t max_degree = 0;
    std::vector<BatchSpec> batches;
};

std::vector<std::string> split_ws(const std::string& s) {
    std::istringstream iss(s);
    std::vector<std::string> out;
    std::string w;
    while (iss >> w) out.push_back(w);
    return out;
}

bool parse_task(const fs::path& path, RoundTask* task, std::string* err) {
    std::ifstream f(path);
    if (!f) {
        *err = "cannot open " + path.string();
        return false;
    }
    std::string line;
    while (std::getline(f, line)) {
        if (line.empty() || line[0] == '#') continue;
        auto w = split_ws(line);
        if (w[0] == "nvars" && w.size() >= 2) {
            task->nvars = static_cast<uint32_t>(std::stoul(w[1]));
        } else if (w[0] == "max_degree" && w.size() >= 2) {
            task->max_degree = static_cast<uint32_t>(std::stoul(w[1]));
        } else if (w[0] == "batch" && w.size() >= 7) {
            BatchSpec b;
            b.id = std::stoi(w[1]);
            for (size_t i = 2; i + 1 < w.size(); i += 2) {
                if (w[i] == "num_mono") b.num_mono = std::stoul(w[i + 1]);
                else if (w[i] == "sched") b.sched = w[i + 1];
                else if (w[i] == "out") b.out = w[i + 1];
            }
            task->batches.push_back(std::move(b));
        } else if (w[0] == "tbl" && w.size() >= 3) {
            if (task->batches.empty()) {
                *err = "tbl line before batch line";
                return false;
            }
            int slot = std::stoi(w[1]);
            if (slot < 0 || slot >= 8) {
                *err = "tbl slot out of range: " + line;
                return false;
            }
            if (task->batches.back().tbl.size() <= static_cast<size_t>(slot))
                task->batches.back().tbl.resize(slot + 1);
            task->batches.back().tbl[slot] = w[2];
        } else {
            *err = "unknown task line: " + line;
            return false;
        }
    }
    if (task->batches.empty()) {
        *err = "no batch lines";
        return false;
    }
    return true;
}

std::vector<uint8_t> read_file(const fs::path& path, size_t expect_bytes,
                               std::string* err) {
    std::ifstream f(path, std::ios::binary);
    if (!f) {
        *err = "cannot open " + path.string();
        return {};
    }
    f.seekg(0, std::ios::end);
    std::streamoff sz = f.tellg();
    f.seekg(0, std::ios::beg);
    if (expect_bytes && static_cast<size_t>(sz) != expect_bytes) {
        *err = "size mismatch " + path.string() + ": " + std::to_string(sz) +
               " != " + std::to_string(expect_bytes);
        return {};
    }
    std::vector<uint8_t> out(static_cast<size_t>(sz));
    f.read(reinterpret_cast<char*>(out.data()), sz);
    if (!f) {
        *err = "short read " + path.string();
        return {};
    }
    return out;
}

void write_file_atomic(const fs::path& path, const std::string& content) {
    fs::path tmp = path;
    tmp += ".tmp";
    {
        std::ofstream f(tmp, std::ios::binary | std::ios::trunc);
        f << content;
        f.flush();
    }
    fs::rename(tmp, path);
}

// 按 (文件路径, 大小) 缓存 device buffer —— 轮内多 batch 共享同一表文件
struct BoCache {
    xrt::device& device;
    std::map<std::pair<std::string, size_t>, xrt::bo> map;

    explicit BoCache(xrt::device& d) : device(d) {}

    xrt::bo get(const std::string& path, int group_id, std::string* err) {
        auto data = read_file(path, 0, err);
        if (!err->empty()) return xrt::bo();
        auto key = std::make_pair(path, data.size());
        auto it = map.find(key);
        if (it == map.end()) {
            auto ins = map.emplace(key,
                xrt::bo(device, data.size(), group_id));
            it = ins.first;
        }
        xrt::bo& bo = it->second;
        auto m = bo.map<uint8_t*>();
        std::copy(data.begin(), data.end(), m);
        bo.sync(XCL_BO_SYNC_BO_TO_DEVICE, data.size(), 0);
        return bo;   // 值拷贝共享同一底层句柄
    }
};

int run(const std::string& xclbin, const fs::path& bridge_dir) {
    std::cout << "[op-round-host] xclbin=" << xclbin
              << " bridge_dir=" << bridge_dir.string() << std::endl;
    xrt::device device = xrt::device(0);
    auto uuid = device.load_xclbin(xclbin);
    auto kernel = xrt::kernel(device, uuid, "op07_round");
    std::cout << "[op-round-host] xclbin loaded, kernel ready" << std::endl;
    write_file_atomic(bridge_dir / "host_ready.txt", "OK\n");

    // 未用表槽的 dummy bo (RTL 侧 rem=0 不访存)
    std::map<int, xrt::bo> dummies;
    auto get_dummy = [&](int gid) -> xrt::bo {
        auto it = dummies.find(gid);
        if (it == dummies.end())
            it = dummies.emplace(gid, xrt::bo(device, ELEM_BYTES, gid)).first;
        return it->second;
    };

    const pid_t parent0 = getppid();
    unsigned seq = 0;
    while (true) {
        if (fs::exists(bridge_dir / "quit.txt")) {
            std::cout << "[op-round-host] quit.txt seen, exit" << std::endl;
            return 0;
        }
        if (getppid() != parent0) {
            std::cout << "[op-round-host] parent exited, exit" << std::endl;
            return 0;
        }
        fs::path rdir = bridge_dir / ("round_" + std::to_string(seq));
        fs::path task = rdir / "task.txt";
        if (!fs::exists(task)) {
            usleep(2000);
            continue;
        }

        RoundTask rt;
        std::string err;
        if (!parse_task(task, &rt, &err)) {
            write_file_atomic(rdir / "done.txt", "ERROR parse task: " + err + "\n");
            return 1;
        }
        const size_t out_bytes = (rt.max_degree + 1) * ELEM_BYTES;
        BoCache cache(device);

        std::cout << "[op-round-host] round " << seq << ": nvars=" << rt.nvars
                  << " D=" << rt.max_degree
                  << " batches=" << rt.batches.size() << std::endl;

        for (const auto& b : rt.batches) {
            auto sched_data = read_file(rdir / b.sched, b.num_mono * 2 * ELEM_BYTES, &err);
            if (!err.empty()) break;
            if (b.num_mono == 0 || b.num_mono > 8) {
                err = "num_mono out of range: " + std::to_string(b.num_mono);
                break;
            }
            auto bo_sched = xrt::bo(device, SCHED_WORDS * ELEM_BYTES,
                                    kernel.group_id(0));
            { auto m = bo_sched.map<uint8_t*>();
              std::copy(sched_data.begin(), sched_data.end(), m); }
            bo_sched.sync(XCL_BO_SYNC_BO_TO_DEVICE, sched_data.size(), 0);

            std::vector<xrt::bo> bo_tbl;
            for (int slot = 0; slot < 8; ++slot) {
                if (slot < static_cast<int>(b.tbl.size()) &&
                    !b.tbl[slot].empty()) {
                    bo_tbl.push_back(cache.get(rdir / b.tbl[slot],
                                               kernel.group_id(1 + slot), &err));
                    if (!err.empty()) break;
                } else {
                    bo_tbl.push_back(get_dummy(kernel.group_id(1 + slot)));
                }
            }
            if (!err.empty()) break;

            auto bo_out = xrt::bo(device, OUT_WORDS * ELEM_BYTES,
                                  kernel.group_id(13));
            {
                auto m = bo_out.map<uint8_t*>();
                std::fill(m, m + OUT_WORDS * ELEM_BYTES, 0);
            }

            // TO_DEVICE 冲刷 (板级实证: 不同 master 写落地顺序无保证)
            usleep(2000);

            // arg 序 = XML id 序: sched, tbl0..7, nvars, k, max_degree, num_mono, out
            kernel(bo_sched,
                   bo_tbl[0], bo_tbl[1], bo_tbl[2], bo_tbl[3],
                   bo_tbl[4], bo_tbl[5], bo_tbl[6], bo_tbl[7],
                   rt.nvars, static_cast<uint32_t>(b.tbl.size()),
                   rt.max_degree, b.num_mono, bo_out);
            // 写可见性: done=互连写接收时刻, 写提交滞后于 done ——
            //   板级: NOC 冲刷, ≥100µs 固定延时实证充分;
            //   hw_emu: 仿真与 host 锁步, usleep 不推进仿真时间, 写提交进度
            //   只能靠发起更多 host↔sim 事务来推进 —— 实测提交耗时随 run 的
            //   事务数增长 (n12 ≈ 2 次 FROM_DEVICE 可见, n14 需更多)。
            // 策略: 反复 FROM_DEVICE 读回直到连续 2 次内容稳定 (每次 sync 都是
            //   一次 host↔sim 往返, 推进仿真), 上限 64 次; 板级首读即正确,
            //   两次稳定后立即退出, 开销可忽略。
            usleep(100000);   // 板级实证首读延时 (≥100µs); emu 下同样先给首拍
            {
                // 固定次数 FROM_DEVICE 往返 (每次都是一次 host↔sim 事务, 推进
                // 仿真), 取最后一次读回 —— hw_emu 的写提交进度只能靠这些事务
                // 推进, "连续两次相同即稳定" 会提前退出读到陈旧值 (实证)。
                for (int it = 0; it < 32; ++it) {
                    bo_out.sync(XCL_BO_SYNC_BO_FROM_DEVICE, out_bytes, 0);
                    if (it < 31) usleep(20000);
                }
            }
            bo_out.sync(XCL_BO_SYNC_BO_FROM_DEVICE, out_bytes, 0);
            auto om = bo_out.map<uint8_t*>();

            if (getenv("ZKML_FPGA_BRIDGE_DEBUG_VERIFY")) {
                // 调试: 回读全部表 bo, 与文件内容比对, 报告 DDR 侧是否被污染
                for (int slot = 0; slot < 8; ++slot) {
                    if (slot >= static_cast<int>(b.tbl.size()) || b.tbl[slot].empty())
                        continue;
                    // 只校验前 4KB (emu 的 FROM_DEVICE 大块同步很慢)
                    size_t vbytes = std::min<size_t>(4096, 4096);
                    auto data = read_file(rdir / b.tbl[slot], 0, &err);
                    if (!err.empty()) continue;
                    xrt::bo bo = cache.get(rdir / b.tbl[slot],
                                           kernel.group_id(1 + slot), &err);
                    if (!err.empty()) continue;
                    bo.sync(XCL_BO_SYNC_BO_FROM_DEVICE, vbytes, 0);
                    auto dm = bo.map<uint8_t*>();
                    size_t diff = 0, first = SIZE_MAX;
                    for (size_t i = 0; i < vbytes; ++i) {
                        if (dm[i] != data[i]) {
                            ++diff;
                            if (first == SIZE_MAX) first = i;
                        }
                    }
                    std::cout << "[verify] round " << seq << " batch " << b.id
                              << " slot " << slot << " " << b.tbl[slot]
                              << " diff_bytes=" << diff
                              << " first=" << (first == SIZE_MAX ? -1 : (long)first)
                              << " dev_val=" << std::hex
                              << static_cast<int>(dm[std::min(first, data.size() - 1)])
                              << " file_val=" << std::dec
                              << static_cast<int>(data[std::min(first, data.size() - 1)])
                              << std::endl;
                }
            }

            std::ofstream rf(rdir / b.out, std::ios::binary | std::ios::trunc);
            rf.write(reinterpret_cast<const char*>(om),
                     static_cast<std::streamsize>(out_bytes));
            rf.close();
            if (!rf) {
                err = "write result failed: " + b.out;
                break;
            }
            std::cout << "[op-round-host]   batch " << b.id << " done ("
                      << b.num_mono << " monomials, " << b.tbl.size()
                      << " slots)" << std::endl;
        }

        if (err.empty()) {
            write_file_atomic(rdir / "done.txt", "OK\n");
        } else {
            std::cerr << "[op-round-host] round " << seq << " ERROR: " << err
                      << std::endl;
            write_file_atomic(rdir / "done.txt", "ERROR " + err + "\n");
            return 1;
        }
        ++seq;
    }
}

}  // namespace

int main(int argc, char** argv) {
    if (argc != 3) {
        std::cerr << "usage: op_round_host <xclbin> <bridge_dir>" << std::endl;
        return 2;
    }
    try {
        return run(argv[1], argv[2]);
    } catch (const std::exception& e) {
        std::cerr << "[op-round-host] FATAL: " << e.what() << std::endl;
        return 1;
    }
}
