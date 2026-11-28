# Render / Tokenizer Endpoint Configuration (T04)

In `llm-d` `v1.0.0` with **vLLM (`v0.31.0`)**, a separate standalone render Deployment is **not required** when `--enable-scale-out` is enabled on the vLLM model servers:

- Each vLLM model server Pod exposes native tokenization/render endpoints directly on port `8000`:
  - `POST /v1/completions/render`
  - `POST /v1/chat/completions/render`
  - `POST /v1/messages/render`
  - `POST /v1/responses/render`
- Both `deploy/model-server/overlays/official-cpu/patch-vllm.yaml` and `deploy/model-server/overlays/experimental-small/patch-vllm.yaml` include `--enable-scale-out`.
- In `deploy/llm-d/precise-prefix-cache-values.yaml`, the EPP `token-producer` plugin uses `vllm.endpointDiscovery` to round-robin tokenization requests across the `Ready` model-server Pods in the `InferencePool`.
- A dedicated standalone render pool (`vllm launch render`) is only required by engines that lack native `/v1/*/render` endpoints (such as SGLang).
