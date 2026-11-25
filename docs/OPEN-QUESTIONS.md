# 待用户拍板的问题（AI 按默认方案继续推进）

## Q1. 合成器路线：先补 GL 还是先做软件合成器？

- **问题**：QEMU 当前构建没有 OpenGL，wlroots/Smithay 的 EGL 路径都跑不通；纯软件 dumb buffer 已验证可行。
- **我的默认**：先补宿主 QEMU 的 OpenGL/virgl（成本最低，能立刻验证「页面能上屏」），
  软件合成器作为 Plan B 同步准备接口。
- **影响**：决定 Phase 3 合成器的实现栈与时间；软件路线要多写 Web 内容的 SHM 合成。
