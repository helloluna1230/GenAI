# APIM OpenAI Failover Gateway (Sweden Central → East US 2)

## 中文说明

这个仓库用于把 **Azure API Management (APIM)** 配置成一个“OpenAI / Azure AI Foundry 推理网关”，通过 **backend pool** 实现主备路由：

- **主用（Primary）**：Sweden Central（`openai-sweden-backend`）
- **故障切换（Failover）**：East US 2（`openai-eastus2-backend`）
- **Backend pool**：`openai-backend-pool`（按 priority 路由）

这种配置可以在 Sweden Central 区域不可用时，自动把流量切换到 East US 2 区域，从而提高服务的可用性。

---

## 仓库文件说明

- `setup-apim-failover.sh`
  - 使用 ARM REST API / Azure CLI 创建或更新：APIM backends、backend pool、API、operation、policy。
  - 支持通过环境变量覆盖订阅/资源组/APIM 名称/后端 URL（脚本内也有默认值）。
- `test-apim-failover.sh`
  - 健康检查、简单压测、读取 APIM backend/pool 状态。
  - 可选：
    - **throttling-429（推荐）**：通过并发/大请求触发 Sweden 的真实 429（后端限流/配额），验证 APIM 同一次请求内 retry 到 East US 2
    - 临时交换 backend pool priority（确定性证明路由到 East US 2，然后自动恢复）
    - 通过“强制主后端失败 + 观察断路器生效”来验证 failover（不交换 priority，更贴近真实故障）
- `apim-policy.xml`
  - 仓库里保留的一份 policy 文件（便于审阅/版本管理）。
  - 注意：`setup-apim-failover.sh` 目前是在脚本里生成 policy 并下发，不是直接读取该文件。

## 中文快速开始

### 前提条件
- Bash
- `az`（Azure CLI），并已登录到正确的订阅（`az login`）
- `curl`
- `jq`
- `python3`
- 已创建 Azure API Management 实例
- 已在 Sweden Central 和 East US 2 区域分别部署 Azure OpenAI / Azure AI Foundry，并确保两个区域的 **deployment name 一致**（对应脚本里的 `DEPLOYMENT_NAME`）
- 已为 APIM 实例启用 Managed Identity，并授予调用两个区域推理资源的权限（以你们租户的 RBAC/角色为准）

额外权限要求（测试脚本会用到）：

- `test-apim-failover.sh` 会调用管理面（ARM）查询/修改 APIM backend/pool（`GET/PATCH`），因此执行脚本的身份需要对 APIM 资源有足够权限（例如 `Contributor`，或包含 `Microsoft.ApiManagement/service/backends/*` 权限的自定义角色）。

### 1）部署/更新 APIM 配置（可重复执行）

运行：

- `./setup-apim-failover.sh`

它会：

- 创建/更新 backends：
  - `openai-sweden-backend`
  - `openai-eastus2-backend`
- 创建 backend pool：`openai-backend-pool`（Sweden=1，EastUS2=2）
- 创建 API（路径 `/openai`）
- 应用策略（Managed Identity 鉴权 + `set-backend-service` 指向 pool）

如果脚本没有执行权限，先运行：`chmod +x ./*.sh`



### 2）运行测试

默认测试：

- `./test-apim-failover.sh`

说明：`setup-apim-failover.sh` 创建 API 时设置了 `--subscription-required true`，因此大多数情况下需要提供 `Ocp-Apim-Subscription-Key`（测试脚本会自动带上）。

正常情况下你会看到：

- 健康检查 `HTTP 200`
- `Backend pool: openai-backend-pool`
- `Backend region (x-ms-region): Sweden Central`

---

## 中文：如何证明已经 failover 到 East US 2

### 关键判据：`x-ms-region`

最简单、最直观的证明是响应头：

- `x-ms-region: East US 2`

这是推理服务（Azure OpenAI / Azure AI Foundry）返回的上游响应头，经过 APIM 代理后通常仍会保留。

### 确定性“主动证明”（可逆、会自动恢复）

脚本支持一个 **RUN_DESTRUCTIVE_TESTS** 模式：

1. 临时把 backend pool priority 交换（让 East US 2 变成 priority=1）
2. 等待 APIM runtime 同步
3. 发起请求并检查 `x-ms-region: East US 2`
4. 恢复原始 priority（脚本正常退出和异常退出都会尝试恢复）

运行：

- `RUN_DESTRUCTIVE_TESTS=1 LOAD_TEST_REQUESTS=0 POOL_PROPAGATION_WAIT=15 ./test-apim-failover.sh`

预期输出证据（关键几行）：

- `Running ACTIVE failover proof (destructive): temporarily swapping pool priorities so East US 2 is primary...`
- `Backend region (x-ms-region): East US 2`
- `Restoring original pool priorities...`

> 注意
> - 这会**短时间改变** pool 的实际路由行为；请仅在非生产环境或可控窗口使用。
> - 如果 `x-ms-region` 没变，通常是 East US 2 没有对应的 `DEPLOYMENT_NAME` 部署，或等待时间不够（把 `POOL_PROPAGATION_WAIT` 调到 20–60 秒）。

### 断路器驱动的 failover 验证（不交换 priority，更贴近真实故障）

这个模式会：

1. 临时把 **主后端（Sweden）** 的模型每分钟令牌数速率限制设置为非常低的值（例如 1000），确保它很快就会失败
2. 连续发送请求，让 APIM backend 的 **circuit breaker** 累积到触发阈值
3. 在断路器打开后，backend pool 会跳过主后端，直接选择 East US 2

运行：

```bash
RUN_DESTRUCTIVE_TESTS=1 \
FAILOVER_METHOD=circuit-breaker \
LOAD_TEST_REQUESTS=0 \
CB_BACKEND_PROPAGATION_WAIT=20 \
CB_CONFIRM_REQUESTS=20 \
./test-apim-failover.sh
```

强证据（你会看到类似输出）：

- `Backend region (x-ms-region): East US 2`
- `Failover flag (X-Failover): false`
- `✓ Confirmed circuit-breaker-based failover: East US 2 with X-Failover=false (no retry)`

解释：

- `x-ms-region: East US 2` 说明最终请求落在 East US 2。
- `X-Failover: false` 说明这次请求 **不需要走 policy 里的 retry**，更符合“backend pool 因断路器打开而直接选了 East US 2”的行为。

如果你只看到 `X-Failover: true`：

- 这通常表示“第一次请求打到主后端失败，然后 policy retry 到 East US 2 成功”，也算 failover，但**更像是 policy 重试驱动**，不是“断路器已经打开后直接跳过主后端”。

---

## 配置项（非常重要：脚本里有硬编码）

### `setup-apim-failover.sh`（硬编码配置）

该脚本默认写死在文件顶部，迁移到其他环境时通常需要修改：

- `SUBSCRIPTION_ID`
- `RESOURCE_GROUP`
- `APIM_NAME` / `APIM_RESOURCE_ID`
- 后端 URL（注意不要带结尾 `/`）：
  - `SWEDEN_BACKEND_URL`（例如：`https://...swedencentral.openai.azure.com`）
  - `EASTUS2_BACKEND_URL`（例如：`https://...eastus2.services.ai.azure.com`）
- API：
  - `API_ID`（默认：`openai-api`）
  - `API_PATH`（默认：`openai`）

### `test-apim-failover.sh`（支持环境变量覆盖）

测试脚本支持用环境变量覆盖一些参数（脚本内有默认值）：

- `APIM_NAME`（默认：`genaigateway`）
- `API_PATH`（默认：`openai`）
- `APIM_SUBSCRIPTION_KEY`
  - 出于安全考虑，仓库里不再提供任何默认值。建议你运行时通过环境变量传入（或使用本地 `.env` 文件），不要把真实 key 提交到代码库。
- `DEPLOYMENT_NAME`（默认：`gpt-4.1`）

压测：

- `LOAD_TEST_REQUESTS`（默认：`10`）

Failover 证明模式：

- `RUN_DESTRUCTIVE_TESTS=1`：开启 failover 验证模式（有些模式是“破坏性”的，有些不是）
- `FAILOVER_METHOD`：
  - `priority-swap`（默认）：临时交换 pool priority，让 East US 2 作为 primary
  - `throttling-429`（推荐）：触发 Sweden 的真实 429，验证同次请求内 retry 到 East US 2
  - `circuit-breaker`：强制主后端失败，观察断路器打开后 pool 跳过主后端
- `POOL_PROPAGATION_WAIT`（默认：`20`）：等待 APIM runtime 刷新配置的时间
- `CB_BACKEND_PROPAGATION_WAIT`（默认：`15`）：断路器测试里，等待 APIM runtime 刷新 backend URL 的时间
- `CB_TRIP_REQUESTS`（默认：`3`）：断路器测试里，用于“触发断路器”的请求数
- `CB_CONFIRM_REQUESTS`（默认：`8`）：断路器测试里，用于“观察断路器生效”的确认请求数
- `CB_FAIL_URL`：断路器测试里，用来临时替换主后端 URL 的“必失败”地址（默认 `https://does-not-exist.invalid`）

### 3）用 429（限流/配额）来验证 failover（推荐：不改 priority，不改后端 URL）

如果你的目标是验证“当主区域被 429 throttling 时，网关会切到 East US 2”，可以用下面方式：

1. 让 Sweden Central 更容易触发 429（通过短时间内大量请求、或加大 `max_tokens`/prompt）
2. policy 检测到 429 后，重试一次并把请求发到 East US 2

运行（会产生一定请求量，请在可控环境下使用）：

```bash
RUN_DESTRUCTIVE_TESTS=1 \
FAILOVER_METHOD=throttling-429 \
LOAD_TEST_REQUESTS=0 \
THROTTLE_TOTAL_REQUESTS=200 \
THROTTLE_CONCURRENCY=20 \
THROTTLE_MAX_TOKENS=2048 \
THROTTLE_PROMPT_CHARS=8000 \
THROTTLE_SLEEP_SECONDS=0 \
./test-apim-failover.sh
```

强证据（关键几行）：

- `Failover flag (X-Failover): true`
- `Failover status (X-Failover-Status): 429`
- `Backend region (x-ms-region): East US 2`

说明：这表示“第一次打到 Sweden 得到 429，APIM 在同一请求内重试到 East US 2 并成功”。
- `TRACE_VERBOSE=1`：打印更多 trace/headers 信息（若 APIM 返回 trace location）
- `TRACE_DUMP=1`：保存原始 trace JSON（仅当返回 `Ocp-Apim-Trace-Location` 时生效）

后端/池子 ID 也可覆盖（通常不用改，除非你改了 setup 脚本里的命名）：

- `POOL_ID`（默认：`openai-backend-pool`）
- `PRIMARY_BACKEND_ID`（默认：`openai-sweden-backend`）
- `SECONDARY_BACKEND_ID`（默认：`openai-eastus2-backend`）

> 注意：测试脚本里用于管理面（ARM）的 `subscriptionId` / `resourceGroup` 目前是硬编码在 URL 里的。
> 如果你把资源部署在其他订阅或资源组，需要同时修改 `test-apim-failover.sh` 里对应的管理面 URL。

---

## 常见问题

### 1）为什么看不到 `Ocp-Apim-Trace-Location`？

有些 APIM 产品/订阅/诊断配置不会把 trace location header 返回给客户端（即使打开 trace）。

本仓库推荐以 `x-ms-region` 作为“请求实际落到哪个区域”的主判据。

### 2）为什么 `x-ms-region` 不会变成 East US 2？

常见原因：

- East US 2 没有部署与 `DEPLOYMENT_NAME` 相同名称的 deployment
- 等待时间不够（把 `POOL_PROPAGATION_WAIT` 调大到 20–60 秒）
- policy/路由规则固定指向某个 backend（而不是 backend pool）

---

## 安全建议

- 不要把真实的 APIM subscription key 写死在脚本里或提交到代码库。
- 更推荐：运行时通过环境变量注入，或使用 Key Vault + APIM Named Values 来管理密钥。

---

## 测试怎么执行（示例）

在仓库目录下执行。

### 1）普通测试（非破坏性）

```bash
LOAD_TEST_REQUESTS=2 ./test-apim-failover.sh
```

正常情况下你会看到：

- 健康检查 `HTTP 200`
- `Backend pool: openai-backend-pool`
- `Backend region (x-ms-region): Sweden Central`

### 2）Failover 证明（可逆，短暂“破坏性”）

该模式会**临时交换** backend pool 的 priority（让 East US 2 变成 priority=1），验证后会自动恢复。

```bash
RUN_DESTRUCTIVE_TESTS=1 LOAD_TEST_REQUESTS=0 POOL_PROPAGATION_WAIT=15 ./test-apim-failover.sh
```

关键证据：

- `Backend region (x-ms-region): East US 2`

> 注意：如果 East US 2 没有部署与 `DEPLOYMENT_NAME` 同名的 deployment，可能无法得到 `x-ms-region: East US 2`（会失败或仍路由回 Sweden）。

---

## 最近一次测试结果（2026-01-29）

本次在 `/home/azureuser/github/genai` 下执行，得到的关键结果如下。

### 普通测试（`LOAD_TEST_REQUESTS=2`）

- `Test 1`：`HTTP 200`
- `x-ms-region`：`Sweden Central`
- backend pool：Sweden priority=1，EastUS2 priority=2

### Failover 证明（`RUN_DESTRUCTIVE_TESTS=1`, `LOAD_TEST_REQUESTS=0`, `POOL_PROPAGATION_WAIT=15`）

- 交换 priority 后等待 15 秒
- 请求返回：`Backend region (x-ms-region): East US 2`
- trace 候选后端包含：`admin-mecg4ap9-eastus2.openai.azure.com`（同时脚本会恢复原 priority）

### 真实 429 failover（`FAILOVER_METHOD=throttling-429`）

- 触发 Sweden 的真实 429 后，观察到：`X-Failover=true` / `X-Failover-Status=429` / `x-ms-region=East US 2`
