# 模型价格与 Usage 费用计划

## 目标

在 Admin Settings 增加模型价格配置页面，并在 Usage / 站点 Agent Stats 中根据 Input、Output、Cache Read、Cache Create token 统计计算 estimated cost。

## Phase 1

1. 新增全局模型价格存储，价格单位统一为 USD / 1M tokens。
2. 价格字段：provider、model、input、output、cache_read、cache_write、currency、enabled、builtin、source、updated_at。
3. 预置常见模型价格；预置数据可在 Settings 中编辑，不做联网自动更新。
4. 新增价格管理 API：列表、新增、更新、删除、恢复内置价格。
5. root 可编辑价格；普通用户只读。
6. `/my-usage` 与 `/sites/:slug/agent-stats` 返回按模型的 estimated_cost、currency 和 unpriced 状态。
7. Admin Settings 新增 Model Pricing 页面，支持搜索、编辑、新增、删除、恢复默认价格。
8. Usage 表增加 Cost，并显示未配置价格的模型数量。

## 费用规则

```text
cost = input_tokens / 1_000_000 * input_price
      + output_tokens / 1_000_000 * output_price
      + cache_read_tokens / 1_000_000 * cache_read_price
      + cache_write_tokens / 1_000_000 * cache_write_price
```

未匹配价格时保留 token 统计，费用显示为未配置，不按 0 计算。input/output 价格是计算必需项；cache read/create 价格缺失时按 0 处理。provider 未返回 cost 时，usage 聚合会使用当前 provider/model 的 Model Prices 配置回算 cost。初版只支持 USD；价格修改后历史 Usage 按当前价格动态计算，不回写历史 token 记录。

## 匹配规则

优先精确匹配 provider + model；后续可扩展模型别名和通配匹配。provider group、自定义模型和未知模型在没有价格配置时保持 unpriced。

## Phase 2

单条 Chat usage 行显示 estimated cost，并在详情中展示单价与计算明细。

## Phase 3

增加价格来源、批量导入导出、价格版本/生效时间、多币种和可选的外部价格同步。
