# Usage 模型公开价格研究

> Anthropic 官方 Pricing 页面已核验 Claude Opus 4.6/4.7/4.8：input $5、output $25、cache read $0.50、cache write $6.25（5 分钟）或 $10（1 小时）/ 1M tokens；QA 采用 5 分钟 cache write 价格。

> 研究日期：2026-09-12  
> 价格单位：USD / 1M tokens。本文是 Usage 中常见模型的公开资料核验记录，不会自动修改 QA 或生产环境的 Model Pricing 配置。

## 结论与计价约定

- 应用侧价格匹配只按 `model`，不按 provider；同名模型只保留一条记录。
- 默认 Pricing Tier 为 **Standard**。
- 默认分界为 **272,000 context tokens**：不超过分界使用 Short Context，超过分界使用 Long Context；官方没有单独 Long Context 价格时不得臆造，应用侧应回退到 Short Context 或标记未配置。
- `unknown` 按用户指定规则映射到 Grok 价格；`x-preview-f-free` 按用户指定规则映射到 `glm-5.3-flash`。这两个是内部别名，不是官方模型名称。
- 本轮只记录公开来源能直接核验的价格。无法从官方页面确认的名称或价格，统一标记为“待确认”，不作为可写入配置的价格依据。

## 已核验的官方资料

### DeepSeek

来源：[DeepSeek API Models & Pricing](https://api-docs.deepseek.com/quick_start/pricing)（页面抓取日期：2026-09-12）。官方页面写明价格按 1M tokens 计费，并区分 cache hit、cache miss、output，以及 peak/off-peak。

| Usage 模型/别名 | 官方对应 | Cache Read（cache hit） | Cache Create（cache miss） | Output | 备注 |
|---|---|---:|---:|---:|---|
| `deepseek-flash` | DeepSeek-V4.1-Flash | $0.003 off-peak / $0.006 peak | $0.15 off-peak / $0.30 peak | $0.60 off-peak / $1.20 peak | 官方推荐模型名；上下文 1M |
| `deepseek-v4-flash` | DeepSeek-V4.1-Flash | 同上 | 同上 | 同上 | 官方说明的 legacy name |
| `deepseek-v4-flash-0731` | 需确认具体供应商路由 | 不直接确认 | 不直接确认 | 不直接确认 | 不应仅凭字符串推断为当前官方计价名 |
| `deepseek-v4-flash-free` | 需确认 | 不适用/待确认 | 不适用/待确认 | 不适用/待确认 | `free` 可能是内部套餐别名 |
| `deepseek-v4.1-flash-expires-on-0910` | 需确认 | 不直接确认 | 不直接确认 | 不直接确认 | 带到期日期的内部/临时别名 |
| `deepseek-v4-pro` | DeepSeek-V4-Pro-0813 | $0.022 off-peak / $0.044 peak | $0.66 off-peak / $1.32 peak | $1.98 off-peak / $3.96 peak | 官方页面称继续提供 API，1M context |

**与 LUAN Standard 字段的映射：** DeepSeek 官方没有 Short/Long 两档，也没有固定的“cache create”术语；本研究建议将 cache hit 映射为 `cache_read_price`、cache miss 映射为 `input_price` 或 `cache_create_price`（具体取决于请求是否命中缓存），output 映射为 `output_price`。peak/off-peak 是时间段价格，不等同于 272K 长上下文价格，不能混写成 Long Context。

### Alibaba Cloud Model Studio（模型存在性核验）

来源：[Recommended models](https://www.alibabacloud.com/help/en/model-studio/models)（页面更新时间显示为 2026-09-11）。页面确认以下名称出现在模型目录中：`qwen3.8-max`、`qwen3.7-plus`、`qwen3.8-flash`、`deepseek-v4-pro-0813`、`deepseek-v4-flash-0731`、`glm-5.2`、`ZHIPU/GLM-5.3`。该页面是模型目录，不是完整价格表，因此本表不填入价格。

| Usage 模型 | 公开核验结果 | 价格 |
|---|---|---|
| `qwen3.8-27b-dev-preview` | 与目录中的 `qwen3.8-*` 系列相近，但未确认是同一模型 | 待确认 |
| `glm-5.2` | 目录明确出现 | 待确认 |
| `zai/glm-5.2` | 可能是带 namespace 的别名 | 待确认 |
| `glm-5.3` | 目录出现 `ZHIPU/GLM-5.3` | 待确认 |

## Usage 模型清单与核验状态

下表保留 Usage 中出现的原始模型字符串。`待确认` 表示不能从本轮访问的官方公开页面直接得到可安全写入的价格，并不表示模型一定不存在。

| Usage 模型 | 归类/别名 | Standard Short / Long 价格状态 | 来源或备注 |
|---|---|---|---|
| `gpt-5.6-luna` | OpenAI/内部别名 | 待确认 | [OpenAI Pricing](https://openai.com/api/pricing/) 未直接公开该名称 |
| `unknown` | 按规则映射到 Grok | 待确认 | 内部别名，使用 Grok 价格需先确认 Grok 具体模型 |
| `anthropic--claude-4.6-opus` | Anthropic/内部命名 | **已核验，已导入 QA**：input $5 / output $25 / cache read $0.50 / cache write $6.25 | [Anthropic Pricing](https://www.anthropic.com/pricing)；对应 Claude Opus 4.6 |
| `grok-4.5` | xAI | **已核验，已导入 QA**：input $2 / output $6 / cache read $0.30 / cache create $0 | [xAI Models](https://docs.x.ai/docs/models)；采用 Short Context，官方 Long Context threshold 为 200K |
| `anthropic--claude-4.7-opus` | Anthropic/内部命名 | **已核验，已导入 QA**：input $5 / output $25 / cache read $0.50 / cache write $6.25 | [Anthropic Pricing](https://www.anthropic.com/pricing)；对应 Claude Opus 4.7 |
| `deepseek-v4-flash-0731` | DeepSeek/兼容别名 | 待确认 | Alibaba 目录有该名称；DeepSeek 官方当前推荐 `deepseek-flash` |
| `anthropic--claude-4.8-opus` | Anthropic/内部命名 | **已核验，已导入 QA**：input $5 / output $25 / cache read $0.50 / cache write $6.25 | [Anthropic Pricing](https://www.anthropic.com/pricing)；对应 Claude Opus 4.8 |
| `gpt-5.5` | OpenAI | **已核验，已导入 QA**：Short input $5 / output $30 / cached input $0.50 / cache create $0 | [OpenAI Pricing](https://openai.com/api/pricing/)；官方该行未列独立 cache-write 价格，QA 设为 0 |
| `gpt-5.6-sol` | OpenAI/内部别名 | 待确认 | 需确认实际上游模型及价格 |
| `deepseek-v4.1-flash-expires-on-0910` | DeepSeek/临时别名 | 待确认 | 日期后缀表明可能是路由或过期别名 |
| `zai-glm-5-2` | Z.ai/GLM 别名 | 待确认 | 需确认具体 API 产品 |
| `deepseek-v4-flash-free` | DeepSeek/免费别名 | 待确认 | 免费套餐不等同于公开 token 价格 |
| `glm-5.2` | GLM | 待确认 | Alibaba 目录确认存在 |
| `x-preview-f-free` | 按规则映射到 `glm-5.3-flash` | 待确认 | 内部免费预览别名 |
| `zai/glm-5.2` | GLM namespace 别名 | 待确认 | 与 `glm-5.2` 可能同模，需由应用路由确认 |
| `glm-5.3` | GLM | 待确认 | Alibaba 目录出现 `ZHIPU/GLM-5.3` |
| `deepseek-flash` | DeepSeek-V4.1-Flash | **已核验** | 见 DeepSeek 表；峰/非峰价格不是 Short/Long |
| `anthropic--claude-4.6-sonnet` | Anthropic/内部命名 | 待确认 | 官方版本/价格待确认 |
| `gpt-5.3-codex` | OpenAI | 待确认 | OpenAI 页面未直接确认该具体名称的可写入价格 |
| `qwen3.8-27b-dev-preview` | Qwen/开发预览 | 待确认 | 目录仅确认 Qwen 3.8 系列，不确认该 27B preview |
| `gpt-5.6-terra` | OpenAI/内部别名 | 待确认 | 需确认实际上游模型及价格 |
| `deepseek-v4-flash` | DeepSeek legacy name | **按 `deepseek-flash` 参考** | 官方说明 legacy name 请求由 V4.1-Flash 服务并按 Flash 价格计费 |
| `claude-fable-5` | Anthropic/内部别名 | 待确认 | 未确认官方模型名称 |
| `glm-5.3-flash` | GLM | 待确认 | 用户指定为 `x-preview-f-free` 的映射目标；价格待确认 |
| `deepseek-v4-pro` | DeepSeek-V4-Pro-0813 | **已核验** | 见 DeepSeek 表；峰/非峰价格不是 Short/Long |
| `glm-4-flash` | GLM | 待确认 | 本轮未取得官方可写入价格 |

## 不应直接写入 Model Pricing 的项目

1. 没有官方模型名称与价格一一对应关系的内部别名：`gpt-5.6-*`、`claude-fable-5`、`x-preview-f-free` 等。
2. 只有目录存在性、没有价格表的模型：当前 GLM/Qwen 目录结果。
3. DeepSeek 的 peak/off-peak：它是时间价格，不是 272K context 的 Long Context 价格。
4. 免费、预览、到期日期后缀：需要先确认实际路由和计费主体。
5. provider 不参与匹配；如果同一 model 在多个 provider 出现，必须先确定统一的公开价格或保持未配置。

## 后续落地建议

- 由管理员确认内部别名到真实上游模型的映射后，再把确认项写入 QA Model Pricing。
- 对 DeepSeek，可先以 `deepseek-flash` 和 `deepseek-v4-pro` 建立模型级记录；若产品暂不支持 peak/off-peak，可选用 peak 价格作为保守估算，并在备注中保留时间段规则。
- OpenAI、Anthropic、xAI、智谱和 Qwen 的价格应在对应官方价格 API/页面能稳定返回具体模型后再导入；本文件中的“待确认”不是零价格。
