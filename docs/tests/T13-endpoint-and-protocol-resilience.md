# T13 — Endpoint Protocol Validation, Stream Abort, and EPP Restart Resilience

## 1. Overview

**T13 (`Endpoint Protocol Validation, Stream Abort, and EPP Restart Resilience`)** verifies the protocol robustness and control-plane fault tolerance of the `llm-d` Gateway + EPP + vLLM stack across three failure domains:

1. **Malformed & Invalid OpenAI API Requests**: Unknown model name (`HTTP 404`), malformed JSON payload (`HTTP 400`), and negative `max_tokens: -5` (`HTTP 400`).
2. **Mid-Stream Client Cancellation (`SSE Abort`)**: Abruptly closing an active streaming HTTP connection after reading `3` SSE chunks (`max_tokens=120`) and verifying that Envoy, EPP, and vLLM immediately abort generation and release the batch slot (`vllm:num_requests_running == 0.0`).
3. **EPP Control-Plane Restart Resilience**: Executing `kubectl rollout restart deployment/llm-d-router-epp` and verifying that the new EPP pod reconciles endpoint readiness (`inference_pool_ready_pods == 2.0`) and resumes routing without error.

| Metadata | Value |
| :--- | :--- |
| **Test ID** | `T13` |
| **Category** | Protocol Validation & Control-Plane Resilience |
| **Primary Script** | [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py) (`run_t13`) |
| **Supporting Manifests** | [`deploy/llm-d/router-values.yaml`](../../deploy/llm-d/router-values.yaml) |
| **Measured Status** | **PASS** |

---

## 2. Why This Test Exists

In an `ext_proc`-mediated inference gateway, protocol errors and abrupt client disconnects traverse two proxy hops (Envoy Gateway and the Go EPP `ext_proc` server) before reaching vLLM's FastAPI/Uvicorn server:

- **What happens if a client sends invalid JSON or requests a model not hosted in the `InferencePool`?** If the EPP `ext_proc` body parser panics on malformed JSON, Envoy returns `HTTP 500/502` or drops the gRPC stream instead of returning a clean `HTTP 400/404`.
- **What happens when a user clicks "Stop Generating" mid-stream?** If Envoy or EPP fails to propagate the TCP FIN/RST to vLLM, the CPU vLLM replica will continue burning AVX-512 cycles generating `120` tokens for a disconnected client, starving legitimate requests.
- **What happens when the `llm-d-router-epp` Deployment rolls or restarts?** Does the new EPP pod immediately rediscover the `2` vLLM pods and ZMQ endpoints?

---

## 3. Relevant Architecture and Components

```mermaid
sequenceDiagram
    autonumber
    participant C as Client (T13 Harness)
    participant E as Envoy Gateway
    participant EPP as llm-d-router-epp (ext_proc)
    participant V as vLLM CPU Pod (:8000)

    Note over C,V: 1. Negative Protocol Cases
    C->>E: POST /v1/chat/completions (model: "non-existent-model-xyz")
    E->>V: Forward Request
    V-->>C: HTTP 404 Not Found
    C->>E: POST /v1/chat/completions ("{bad json payload")
    E-->>C: HTTP 400 Bad Request
    C->>E: POST /v1/chat/completions (max_tokens: -5)
    E-->>C: HTTP 400 Bad Request

    Note over C,V: 2. Mid-Stream Client Cancellation
    C->>E: POST /v1/chat/completions (stream: true, max_tokens: 120)
    E->>V: Start Streaming Generation
    V-->>C: SSE Chunk 1, Chunk 2, Chunk 3
    C->>E: resp.close() (TCP FIN / Abort after 3 chunks)
    E->>V: Cancel Upstream HTTP Stream
    Note over V: Abort request in continuous batcher\nvllm:num_requests_running -> 0.0

    Note over C,V: 3. EPP Control-Plane Rollout Restart
    C->>EPP: kubectl rollout restart deploy/llm-d-router-epp
    EPP->>V: Re-establish Endpoint Watch & ZMQ SUB
    Note over EPP: inference_pool_ready_pods == 2.0
    C->>E: Post-Restart Verification Request
    E-->>C: HTTP 200 OK (TTFT: 0.6171s)
```

---

## 4. Files, Manifests, and Code Involved

| File Path | Role in T13 |
| :--- | :--- |
| [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py) | Implements `run_t13()`. |
| [`artifacts/test-results/audit-2026-10-22/T13-endpoint-protocol-resilience.json`](../../artifacts/test-results/audit-2026-10-22/T13-endpoint-protocol-resilience.json) | Raw JSON output for all 3 sub-tests. |

---

## 5. Prerequisites and Initial State

- Active `llm-d` stack in `optimized-baseline` mode with `2` Ready vLLM pods and `1` Ready `llm-d-router-epp` pod.

---

## 6. Test Procedure (Step-by-Step)

1. **Sub-Test 1: Protocol Validation (Negative Cases)**:
   - Send `POST /v1/chat/completions` with `"model": "non-existent-model-xyz"` -> verify `HTTP 404` (`400` or `404` accepted).
   - Send `POST /v1/chat/completions` with raw string `"{bad json payload"` -> verify `HTTP 400`.
   - Send `POST /v1/chat/completions` with `"max_tokens": -5` -> verify `HTTP 400` (`400` or `422` accepted).
2. **Sub-Test 2: Mid-Stream Client Cancellation**:
   - Send a streaming request (`"max_tokens": 120, "stream": true`) requesting a long 200-word story.
   - Read exactly `3` `data:` SSE lines (`stream_abort_chunks_read == 3`), then immediately call `resp.close()` to tear down the client socket.
   - Wait `2s` and scrape `/metrics` on both vLLM pods to verify `vllm:num_requests_running == 0.0` (confirming the server aborted the remaining ~117 tokens rather than continuing to generate them in the background).
   - Send a follow-up request (`max_tokens: 8`) to verify the gateway and backend remain healthy (`HTTP 200`).
3. **Sub-Test 3: EPP Control-Plane Rollout Restart**:
   - Execute `kubectl rollout restart deployment/llm-d-router-epp -n llm-d-cpu-lab` and wait for `kubectl rollout status` (`timeout=180s`).
   - Port-forward to the new EPP pod (`:9090/metrics`) and verify `llm_d_epp_ready_endpoints == 2.0`.
   - Send a post-restart inference request through the router (`svc/llm-d-router-epp:80`) and verify `HTTP 200` and sub-second TTFT.

---

## 7. Commands Executed

```bash
python3 scripts/benchmark_runner.py \
  --namespace llm-d-cpu-lab \
  --tests T13 \
  --output-dir artifacts/test-results/audit-2026-10-22
```

---

## 8. Expected Behavior

- Unknown model returns `404`, malformed JSON returns `400`, negative `max_tokens` returns `400`.
- Closing the client socket after `3` SSE chunks aborts the request on vLLM (`vllm_num_requests_running_after_abort == 0.0`).
- Restarting `llm-d-router-epp` completes cleanly, reports `epp_ready_endpoints_after_restart == 2.0`, and serves post-restart traffic with `HTTP 200`.

---

## 9. Actual Measured Results

From [`artifacts/test-results/audit-2026-10-22/T13-endpoint-protocol-resilience.json`](../../artifacts/test-results/audit-2026-10-22/T13-endpoint-protocol-resilience.json):

| Sub-Test / Check | Expected | Measured Value | Status |
| :--- | :---: | :---: | :---: |
| **Unknown Model (`"non-existent-model-xyz"`)** | `400` or `404` | **`404`** | **PASS** |
| **Malformed JSON (`"{bad json payload"`)** | `400` | **`400`** | **PASS** |
| **Negative `max_tokens` (`-5`)** | `400` or `422` | **`400`** | **PASS** |
| **Mid-Stream Abort (`stream_abort_chunks_read`)** | `3` chunks | **`3` chunks** (`elapsed: 1.076s`) | **PASS** |
| **Post-Abort Running Requests (`vllm:num_requests_running`)** | `0.0` | **`0.0`** | **PASS** |
| **Post-Abort Follow-Up Request Status** | `200` | **`200`** | **PASS** |
| **EPP Rollout Restart Readiness (`epp_ready_endpoints_after_restart`)** | `2.0` | **`2.0`** | **PASS** |
| **Post-EPP-Restart Request Status & TTFT** | `200` | **`200`** (`TTFT: 0.6171s`) | **PASS** |

---

## 10. Evidence Artifacts

- [`artifacts/test-results/audit-2026-10-22/T13-endpoint-protocol-resilience.json`](../../artifacts/test-results/audit-2026-10-22/T13-endpoint-protocol-resilience.json)

---

## 11. Technical Analysis and Interpretation

1. **Graceful `ext_proc` Handling of Malformed Payloads**:
   - When `"{bad json payload"` is sent to Envoy, the EPP `ext_proc` filter does not crash or drop its gRPC stream; instead, the request fails cleanly with `HTTP 400 Bad Request`.
2. **Immediate Compute Reclamation on Client Disconnect**:
   - At `~14.3 tok/s` (`70ms/tok`), generating `120` tokens on CPU takes `~8.4s` of sustained 6-core AVX-512 execution. By closing the stream after `3` chunks (`1.076s` elapsed) and verifying `vllm:num_requests_running == 0.0` two seconds later (`3.076s` elapsed—well before an uncancelled `8.4s` generation would finish), `T13` proves that Envoy propagates TCP stream cancellation through to vLLM's async engine, immediately freeing CPU compute and KV-cache blocks.
3. **Stateless Control-Plane Recovery**:
   - Restarting `llm-d-router-epp` takes only a few seconds because the new EPP pod immediately discovers the `2` Ready vLLM pods via the Kubernetes EndpointSlice API (`epp_ready_endpoints_after_restart: 2.0`) and serves the next request with a `0.6171s` TTFT.

---

## 12. Pass/Fail Criteria

| Criterion | Requirement | Measured Value | Result |
| :--- | :--- | :--- | :---: |
| **Negative Protocol Cases Handled (`4xx`, no `5xx`)** | `404, 400, 400` | `404, 400, 400` | **PASS** |
| **Mid-Stream Abort Frees vLLM Slot** | `vllm_num_requests_running_after_abort == 0.0` | `0.0` | **PASS** |
| **EPP Rollout Restart Recovers Ready Endpoints & Traffic** | `ready == 2.0` and `status == 200` | `2.0` ready, `HTTP 200` (`0.6171s` TTFT) | **PASS** |

---

## 13. Limitations and Caveats

- When `llm-d-router-epp` runs with `replicas: 1` (the lab default), there is a brief (`~2–3s`) window during `kubectl rollout restart` while the new pod starts. Production deployments can run `replicas: 2` for `llm-d-router-epp` behind the `ext_proc` Service.

---

## 14. Related Learning Modules and Tests

- **Learning Modules**:
  - [`03-request-lifecycle.md`](../learning/03-request-lifecycle.md)
  - [`04-router-envoy-epp.md`](../learning/04-router-envoy-epp.md)
- **Related Tests**:
  - [`T02-epp-routing-and-failover.md`](T02-epp-routing-and-failover.md)
  - [`T07-scaling-and-recovery.md`](T07-scaling-and-recovery.md)
