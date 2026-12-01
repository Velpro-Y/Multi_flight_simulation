# 本地集成验证 2026-11-16

来源：`codex/scene3-ground-direction`，提交 `131b83f`。
本地工作分支：`codex/scene3-workbench-20261116`。
更新前的未提交内容保存在 Git stash `backup-before-scene3-sync-20261116`，并已恢复合并。

## 实测

- 最终实验：`run-ce285c00b8e3`，统一 HTTP `/api/runs` 入口启动场景三 0.2.0。
- 16 次实时 Dify 决策，复用决策 0 次；仿真时间 7.72 秒；done=true。
- 航向变化 177.2311°；最大实际轮角 75°；末速度 3.7749 kn。
- 七项硬门槛通过，status=succeeded。本次没有观察到 MATLAB 崩溃。
- 轨迹、动作、Dify 原始回答及报告在 `data/runs/run-ce285c00b8e3/`。
- 此次运行直接到达终态，无需手动续跑；暂停、续跑、不重复 reset、断连和取消由模拟环境回归测试验证。
- 场景一未在此次任务中重新执行真实 MATLAB 全流程。

## 发现与修复

本机 Dify `/parameters` 返回空的 user_input_form，没有声明 scene_prompt。
首次地面实验 `run-600f6c1bdeba` 因收到旧场景一文字响应而失败，未推进仿真，工作进程已关闭。
地面请求现在同时在 query 中发送完整场景约束，第二次实验完整通过；未改动远端 Dify 应用配置。
仓库 DSL 的执行模式指令已同步修正，后续重新导入时可按 scene_prompt 区分模式。

MATLAB 路径统一为可配置项；地面工作进程单次实验复用，并使用独立临时目录。
初始化失败和正常结束均清理工作进程；Dify 等待上限从 180 秒调整为 2100 秒。
前端区分地面与空中遥测，地面无需配平即可启动，刷新恢复只要求 run_id。

## 自动验证

- Python：43 项 pytest 通过。
- Node：frontend/app.js 语法检查通过。
- Node VM 前端逻辑测试：地面直接启动、单位/遥测、手动继续按钮、场景一配平门控通过。
- git diff --check 通过。

本次固定右转试验通过不代表全部地面工况或长期稳定性验证；约 5 kn 是控制目标，不能据此声称恒速达标。
