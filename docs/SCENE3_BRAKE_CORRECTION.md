# 场景三差动刹车纠偏试验

日期：2026-11-24。对应《场景规范文档》场景三表8试验点2-4及表15操作程序。交付在 `codex/scene3-ground-direction`，提示词0.4.0为候选，未发布。

## 试验依据和配置

原文要求100kn地面滑跑，偏离跑道中线大于50ft后实施差动刹车，方向变化趋势正确，最终偏差不超过30ft。当前使用原生6DOF飞机，质量约2288.231kg、重心及机轮几何沿用现有模型；不套用原文46.9t及12%重心。因此本例是该试验点在当前模型中的功能映射。

默认从45ft横向偏差、向外2°航向、100kn开始自然滑跑，使模型实际跨越50ft阈值。跑道中线Ye=0，无风。前轮固定0，左右油门相同，自动刹车关闭；纠偏执行量为左右手动刹车差。

原文的方向及30ft指标单独记录在 `document_core_indicators`。为检查“稳定后结束”，本项目另外设置工程检查：偏差回到±30ft，航向误差≤3°、偏航率≤1°/s、横向速度≤0.75m/s，连续保持1s。后四项数值是本次实现的稳定性条件，不是原文给出的量化指标。综合评估同时检查这些条件；本轮仿真时限20s。

## 接口和执行流程

```http
GET /api/scenarios/ground_direction/parameters?experiment=brake_correction
GET /api/ground-direction/action-schemas
POST /api/runs
```

```json
{
  "scene_id": "ground_direction",
  "prompt_version": "0.4.0",
  "parameters": {
    "experiment": "brake_correction",
    "initial_speed_kn": 100,
    "initial_lateral_deviation_ft": 45,
    "initial_heading_deg": 2,
    "max_simulation_time_s": 20
  }
}
```

初始地速固定100kn；初始偏差范围±80ft，航向范围±5°，仿真时限5～20s。只有上述默认工况进行了真实Dify试验。省略版本仍使用已发布0.2.0转向流程，纠偏需显式选择0.4.0。

运行顺序：模型初始化 → 监测偏差 → 实际超过50ft后触发 → Dify每0.5s决定一次左右刹车 → 根据偏差、横向速度、航向和偏航率继续纠偏 → 回收并稳定保持或超时/不安全终止。

0.4动作仍使用七字段JSON。前轮必须0，左右油门必须相同，刹车模式必须手动且不得预位自动刹车。尚未触发时两侧刹车必须0。原始动作、实际刹车输出、状态和连续模型响应全部保存。

## 验证结果

| 验证 | 结果 |
| --- | --- |
| 100kn短时物理检查 | 初始速度和横向位置实际生效，持续接地；左、右单侧0.1刹车的初始偏航力矩分别约−419.62、+419.62N·m |
| 模型参考控制 | `brake-correction-reference-41a05a20`，39步、19.5s，最终偏差−0.80ft，稳定1.077s，13项综合检查通过；Dify调用0 |
| 5s零刹车检查 | `brake-correction-coast-71a65b42`，偏差45→63.08ft，未回收；Dify调用0 |
| 真实Dify闭环 | `run-e9ca84f93122`，40次新决策、0次复用；峰值58.71ft，20s末偏差−6.98ft，13项检查中11项通过，综合未通过 |

Dify本轮正确等待50ft触发并使用差动刹车，前轮0、左右油门一致、自动刹车关闭。状态连续、全程接地且安全，最大绝对滚转0.350°，末速度61.87kn。

约13s时偏差已回到30ft以内，但随后左右刹车交替，未及时将航向对正。结束时航向−2.951°、偏航率−0.095°/s、横向速度−1.638m/s，稳定计时0。原文方向和偏差核心指标达成，但工程稳定保持及完成门槛未通过，状态为 `completed_with_failures`。本轮不称为完整验收通过。

参考控制仅用于模型直连测试，没有接管Dify动作。5s零刹车检查只证明初期偏差仍在扩大，不作为20s算法收益对照。下一步是改善回收阶段的预测与反向制动策略，复验前不发布0.4.0。本轮不再追加模型调用。

## 复验和数据

### 0.4.1单次改进尝试

同日新增0.4.1候选，将模型参考控制中的前视偏差、航向和偏航反馈规则写入提示词，由Dify逐步计算输出；仿真端没有新增控制器，参数、步长和判据不变。83项代码测试通过，保护内容哈希与0.4.0一致。

仅复验一次：`run-4f284b827eb5`，40次新决策、0次复用，20s末偏差33.85ft、横向速度−0.730m/s。横向速度减小，但未回到30ft内，综合10/13项通过，较0.4.0的偏差回收退化，不接受该候选。

离线核对发现38步与提示内参考规则的刹车差相差超过0.01，19步方向相反；参考值只用于事后诊断，没有接管真实仿真。数值反馈规则未被大模型可靠执行，不能把模型参考控制能通过等同于该提示词能通过。

0.4.1已记录失败回归，保持候选且禁止发布，原版本和默认发布版本不变；本轮不追加试验。交付见 `resources/validation/ground_correction_041_20261124/`。后续宜先用少量关键状态检查简洁的阶段策略，再决定是否值得完整复验。

```powershell
python scripts/verify_brake_correction_dify.py --prompt-version 0.4.1
# 只查询已有运行，不产生新决策
python scripts/verify_brake_correction_dify.py --run-id run-4f284b827eb5
```

```powershell
$env:PYTHONPATH="$PWD\src"
# 零Dify的参考控制或零刹车检查
python scripts/verify_brake_correction_model.py
python scripts/verify_brake_correction_model.py --mode coast
# 提交一次新的Dify纠偏试验
python scripts/verify_brake_correction_dify.py
# 只查询/核对已有运行
python scripts/verify_brake_correction_dify.py --run-id run-e9ca84f93122
# 读取已保存数据作图
python scripts/plot_brake_correction.py --run-id run-e9ca84f93122
```

### 0.4.2对正策略与手动复验

0.4.2从0.4.0派生。后端根据实时横向偏差、横移速度、航向和偏航率计算参考航向与预计航向误差。这两个量进入每步Dify观测，并随运行归档。Dify根据误差选择左右刹车和力度，实际动作仍取自每步Dify响应。复验沿用0.5秒步长、20秒时限、50 ft触发、30 ft回收及1秒稳定条件。0.4.2目前为待验证候选。

在项目根目录使用 PowerShell 执行：

```powershell
$env:PYTHONPATH = Join-Path $PWD 'src'
$simPython = 'C:\Users\velpro\.conda\envs\simulink\python.exe'

# 同初值的20秒零刹车滑跑，Dify调用为0
& $simPython scripts/verify_brake_correction_model.py --mode coast

# 可选：在本机执行纠偏代码及API回归，Dify调用为0
& $simPython -m pytest tests/test_brake_correction.py -q
```

零刹车对照的 `summary.json` 记录末偏差、峰值偏差、末横向速度和最长稳定时间。脚本的 `passed` 表示完整记录了安全接地、刹车输出为零的20秒对照。是否自然回到30 ft看 `metrics.final_within_30ft`。零刹车对照和0.4.2均使用零油门。历史0.4.0中有两步使用了非零对称油门，与它比较时需考虑这一差别。

启动Dify，重启项目后端以加载新候选。在一个PowerShell窗口执行 `powershell -ExecutionPolicy Bypass -File .\scripts\start.ps1`。在另一个窗口进入项目根目录并执行：

```powershell
$env:PYTHONPATH = Join-Path $PWD 'src'
$simPython = 'C:\Users\velpro\.conda\envs\simulink\python.exe'
& $simPython scripts/verify_brake_correction_dify.py --prompt-version 0.4.2
```

一次完整复验最多40次Dify请求。拿到 `RUN_ID` 后，可用脚本的 `--run-id` 参数重新查看原任务。通过 `evaluation.document_core_indicators` 查看30 ft回收等原文核心指标，通过 `evaluation.engineering_stability` 查看附加稳定条件，通过 `evaluation.passed` 查看综合结果。

手动复验结果（`run-5602bdc3b112`）显示，0.4.2 在20秒末把偏差收至 −1.80 ft，原文核心指标通过。末横向速度为 −0.801 m/s，超过项目设置的绝对值上限0.75 m/s，稳定计时为0。记录中，偏差从 +0.81 ft 到 −0.52 ft 后，下一步预计航向误差由 −6.86° 变为 +2.01°，Dify从右刹车切换为左刹车。

同期的零刹车对照 `brake-correction-coast-25195f9b` 在18秒处中断，最后记录偏差34.14 ft、横向速度 −1.56 m/s。MATLAB日志记录堆损坏退出，并反复报告 Dataset 磁盘日志与 Fast Restart 不兼容。零刹车模式现已关闭该磁盘日志，可用同一条 coast 命令复跑20秒。

0.4.3候选在预计位置进入±20 ft后以0°航向为参考，参考航向在跨中线时连续。每轮附带刹车方向提示，Dify继续输出实际刹车指令。

### 20秒对照及0.4.3手动复验

关闭零刹车模式的磁盘日志后，对照 `brake-correction-coast-f6fab15c` 完整记录20秒，实际左右刹车全程为0。下表首次进入时间按跨越50 ft触发线之后的0.5秒步末观测计算。

| 运行 | 首次回到±30 ft | 20秒末横向偏差 | 20秒末横向速度 | 稳定保持 |
| --- | --- | --- | --- | --- |
| 零刹车对照 `brake-correction-coast-f6fab15c` | 19.0 s | +23.30 ft | −1.75 m/s | 0 s |
| 0.4.2 `run-5602bdc3b112` | 12.5 s | −1.80 ft | −0.801 m/s | 0 s |
| 0.4.3 `run-c9c23b4849c2` | 12.5 s | −5.06 ft | −1.123 m/s | 0 s |
| 0.4.4 `run-4a4f2081a70c` | 12.0 s | −1.00 ft（19.5 s 结束） | −0.565 m/s（19.5 s 结束） | 1.065 s |

该初始工况下，模型零刹车也会自然回到30 ft以内。0.4.2和0.4.3比零刹车对照早6.5秒回到范围，0.4.4早7秒。样本各为一次，结论限于该工况。

0.4.3的40步刹车侧与提示一致，跨中线后保持右刹车。16～20秒右刹车指令为0.08～0.30，其间横向速度绝对值由约1.35 m/s逐步降至1.123 m/s，仍超过0.75 m/s。相较0.4.2，0.4.3末横移多0.322 m/s，末绝对偏差也更大。0.4.2是这两次运行中更接近综合判据的对照版本，0.4.3本例综合未通过。

### 0.4.4刹车幅值建议与手动验证

已通过的模型参考运行 `brake-correction-reference-41a05a20` 在16～19秒的选取时刻使用约0.65～0.73的右刹车，19.5秒满足1秒稳定保持。0.4.4沿用该参考反馈，按首次触发侧固定参考横向位置（右侧+15 ft，左侧−15 ft），解决旧规则随当前偏差符号翻转的问题。候选在每步状态中提供刹车侧和归一化幅值建议，实际控制取自Dify应答。因此该候选测试的是带明确反馈建议的Dify闭环。

先在项目根目录测试0.4.4的参考反馈本身，Dify调用为0：

```powershell
$env:PYTHONPATH = Join-Path $PWD 'src'
$simPython = 'C:\Users\velpro\.conda\envs\simulink\python.exe'
& $simPython scripts/verify_brake_correction_model.py --mode guided_reference
```

查看 `checks.correction_passed` 和本次运行目录中的 `evaluation.json`。模型直连通过后，重启后端加载0.4.4，再手动执行一次真实闭环：

```powershell
& $simPython scripts/verify_brake_correction_dify.py --prompt-version 0.4.4
```

本例沿用100 kn、45 ft、2°和20秒时限。综合判据要求末偏差在±30 ft以内，以及横向速度、航向和偏航率连续1秒满足稳定条件。报告的 `brake_guidance.steps_outside_0_02_tolerance` 用于核对动作与建议的偏差。

手动验证于2026年11月30日完成。模型直连 `brake-correction-guided_reference-00da1047` 在19.5秒通过，最终偏差−0.80 ft、横向速度−0.562 m/s、稳定保持1.080秒，Dify调用0次。真实闭环 `run-4a4f2081a70c` 在19.5秒通过13项检查，39次新Dify决策，复用0次。第24步右刹车实际为0.060，建议为0.147，其余38步与建议相差不超过0.02。0.4.4保持候选，本次验收范围为上述原生6DOF工况。

首次模型直连 `brake-correction-guided_reference-d6fdd6c3` 在2秒因MATLAB进程堆损坏退出。磁盘日志与 Fast Restart 的不兼容警告在重跑成功后仍出现。纠偏工作进程现统一关闭 Dataset 磁盘日志，保留工作区信号与逐步归档，该运行设置待后续验证。

精简数据与结果图在 `resources/validation/ground_correction_20261124/`；完整数据在对应本机 `data/runs/`。0.2转向、0.3刹车覆盖、0.4差动纠偏是不同实验，不混用通过判据。82项代码测试通过，包括旧流程回归、两侧纠偏方向、触发时序及不满足稳定条件时拒绝通过。

### 左偏镜像复验

右偏长时基准 `run-dee620a71b1d` 使用 100 kn、+45 ft、+2°、35 s 时限和 6 s 稳定要求，24.50 s 完成，连续稳定 6.07 s。镜像工况将横向偏差与航向偏差同时改为 −45 ft 和 −2°。

```powershell
$env:PYTHONPATH = Join-Path $PWD 'src'
$simPython = 'C:\Users\velpro\.conda\envs\simulink\python.exe'
$mirrorArgs = @('--initial-lateral-deviation-ft', '-45', '--initial-heading-deg', '-2', '--duration-s', '35', '--stable-hold-s', '6')
& $simPython scripts/verify_brake_correction_model.py --mode guided_reference @mirrorArgs
```

模型直连报告显示 `passed: true` 后，启动 Dify 和项目后端，在同一个 PowerShell 窗口执行一次闭环复验。

```powershell
& $simPython scripts/verify_brake_correction_dify.py --prompt-version 0.4.4 @mirrorArgs
```

在 `evaluation.json` 核对 `differential_direction_correct`、`stable_recovery` 和 `completed`。预期越过 −50 ft 后首次以右主轮刹车向中线纠偏，最终回到 ±30 ft 并满足 6 s 连续稳定要求。Dify 复验另核对 `fresh_call_each_step`。

模型直连 `brake-correction-guided_reference-58b1e3b0` 的首次刹车方向正确，35 s 时偏差 −29.69 ft、航向偏差 +3.60°、横向速度 +0.741 m/s。原文三项核心指标通过，工程稳定性和完成判据未通过。两侧工况在零刹车的 1 s 时均出现约 −0.307°/s 偏航，当前记录可确认自然滑跑存在同向偏航，具体力矩来源待模型侧定位。

保持工况和判据一致，在模型直连中把参考刹车指令的归一化上限从 0.8 调到 1.0 做单因素对照。检查进入目标区间的时间、末航向和连续稳定时间。

```powershell
& $simPython scripts/verify_brake_correction_model.py --mode guided_reference @mirrorArgs --max-brake 1.0
```

后台复跑 `brake-correction-guided_reference-2e5deade` 完成 35 s，末偏差 −25.99 ft，航向 +3.38°，稳定保持 0 s。单独提高刹车上限缩小了偏差，仍未通过。

候选 `0.4.5` 在首次左偏触发后采用 1.0 刹车上限、10°参考航向上限和 6 s 横向预测时间。提高航向上限用于加快前段回正，延长预测时间用于提前减小后段航向偏差。使用原工况和判据做模型直连，运行 `brake-correction-guided_reference-062a6f82` 在 31.00 s 通过 13 项检查，末偏差 −19.01 ft，稳定保持 6.19 s。

```powershell
& $simPython scripts/verify_brake_correction_model.py --mode guided_reference @mirrorArgs --max-brake 1.0 --max-heading-deg 10 --lookahead-s 6
& $simPython scripts/verify_brake_correction_dify.py --prompt-version 0.4.5 @mirrorArgs
```

Dify 闭环 `run-c407b2a50924` 在 31.00 s 完成，62 次逐步调用，复用 0 次。最终横向偏差 −19.01 ft、航向偏差 +1.55°、横向速度 +0.363 m/s，连续稳定 6.19 s，13 项检查全部通过。候选 0.4.5 本次验证覆盖上述左偏工况，场景三的发布版本保持 0.2.0。
