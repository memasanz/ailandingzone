inference_api_type = "OpenAIV1"
features = {
  unified_ai_api        = false
  api_center_onboarding = false
}
model_aliases = [
  { name = "fast", models = ["gpt-4.1-mini"], strategy = "priority" },
]
