// 最小 XRT host 程序: 枚举设备 → (可选) 加载 xclbin → (可选) 执行 kernel 并校验
// 用法:
//   hello_u250                                  # 只打印设备信息
//   hello_u250 <kernel.xclbin> [kernel_name]    # 加载 xclbin; 若给 kernel 名则跑一次默认用法
//
// 编译: make -C host (或见 Makefile)
#include <xrt/xrt_device.h>
#include <xrt/xrt_bo.h>
#include <xrt/xrt_kernel.h>
#include <iostream>
#include <stdexcept>
#include <vector>

int main(int argc, char** argv) {
    try {
        unsigned int dev_index = 0;
        auto device = xrt::device(dev_index);
        std::cout << "device[" << dev_index << "]: " << device.get_info<xrt::info::device::name>()
                  << std::endl;
        std::cout << "  bdf   : " << device.get_info<xrt::info::device::bdf>() << std::endl;

        if (argc < 2) {
            std::cout << "(未提供 xclbin, 仅枚举设备)" << std::endl;
            return 0;
        }
        const char* xclbin_path = argv[1];
        auto uuid = device.load_xclbin(xclbin_path);
        std::cout << "xclbin loaded: " << xclbin_path << " uuid=" << uuid.to_string() << std::endl;

        if (argc < 3) return 0;
        const char* kernel_name = argv[2];
        auto kernel = xrt::kernel(device, uuid, kernel_name);
        std::cout << "kernel '" << kernel_name << "' instantiated" << std::endl;

        // 默认用法: 3 个指针参数 (a,b,c) + 2 个标量 (n, op_sel) —— OP-01 顶层布局。
        // 真实对拍数据由 host 对拍程序 (M2) 提供, 这里只做最小通路验证:
        // 1 个元素 n=1, op=2 (mul)。
        const size_t ELEM_BYTES = 32;
        auto bo_a = xrt::bo(device, ELEM_BYTES, kernel.group_id(0));
        auto bo_b = xrt::bo(device, ELEM_BYTES, kernel.group_id(1));
        auto bo_c = xrt::bo(device, ELEM_BYTES, kernel.group_id(2));
        {
            auto a_map = bo_a.map<unsigned char*>();
            auto b_map = bo_b.map<unsigned char*>();
            std::fill(a_map, a_map + ELEM_BYTES, 0);
            std::fill(b_map, b_map + ELEM_BYTES, 0);
            bo_a.sync(XCL_BO_SYNC_BO_TO_DEVICE, ELEM_BYTES, 0);
            bo_b.sync(XCL_BO_SYNC_BO_TO_DEVICE, ELEM_BYTES, 0);
        }
        kernel(bo_a, bo_b, bo_c, 1, 2);  // 阻塞执行 n=1, op_sel=2 (mul)
        {
            auto c_map = bo_c.map<unsigned char*>();
            bo_c.sync(XCL_BO_SYNC_BO_FROM_DEVICE, ELEM_BYTES, 0);
            std::cout << "c[0] = 0x";
            for (int i = 31; i >= 0; --i)  // canonical LE 字节序打印
                std::cout << std::hex << static_cast<int>(c_map[i]);
            std::cout << std::dec << std::endl;
        }
        std::cout << "hello_u250: DONE" << std::endl;
        return 0;
    } catch (const std::exception& e) {
        std::cerr << "hello_u250: ERROR: " << e.what() << std::endl;
        return 1;
    }
}
