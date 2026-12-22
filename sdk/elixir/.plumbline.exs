Code.require_file("checks/intent_challenge.exs", __DIR__)

[
  coverage: [threshold: 95],
  api: [
    enabled: true,
    required:
      ~w(Ixway.Client Ixway.Client.Annotations Ixway.Client.Annotations.Transport
                 Ixway.Client.Batches Ixway.Client.Disclosure Ixway.Client.Discovery
                 Ixway.Client.Economics Ixway.Client.Error Ixway.Client.Intent Ixway.Client.Observe)
  ],
  obligations: [
    enabled: true,
    required: ["client.intent", "client.annotations", "client.transport"]
  ],
  plugins: [IxwayClient.IntentChallenge]
]
