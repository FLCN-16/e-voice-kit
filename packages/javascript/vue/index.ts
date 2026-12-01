import { onBeforeUnmount, readonly, ref } from "vue";
import { EVoiceKitClient, type ClientOptions, type ConnectOptions } from "@e-voice-kit/client";

/** Vue composable around EVoiceKitClient. */
export function useEVoiceKit(options: ClientOptions) {
  const client = new EVoiceKitClient(options);
  const state = ref<"disconnected" | "connecting" | "connected">("disconnected");
  const error = ref<Error | null>(null);
  const remoteTracks = ref<MediaStreamTrack[]>([]);
  const off = [
    client.on("state", value => { state.value = value; }),
    client.on("error", value => { error.value = value; }),
    client.on("track", event => { remoteTracks.value = [...remoteTracks.value, event.track]; })
  ];
  onBeforeUnmount(() => { off.forEach(remove => remove()); client.disconnect(); });

  return {
    client, state: readonly(state), error: readonly(error), remoteTracks: readonly(remoteTracks),
    connect(args: ConnectOptions) { error.value = null; return client.connect(args); },
    publishMicrophone(args?: { constraints?: MediaStreamConstraints }) { return client.publishMicrophone(args); },
    disconnect() { client.disconnect(); remoteTracks.value = []; }
  };
}

export { EVoiceKitClient } from "@e-voice-kit/client";
