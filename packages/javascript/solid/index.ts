import { createSignal, onSettled } from "solid-js";
import { EVoiceKitClient, type ClientOptions, type ConnectOptions } from "@e-voice-kit/client";

/** SolidJS 2.0 primitive around EVoiceKitClient. Create it inside a component owner. */
export function useEVoiceKit(options: ClientOptions) {
  const client = new EVoiceKitClient(options);
  const [state, setState] = createSignal<"disconnected" | "connecting" | "connected">("disconnected");
  const [error, setError] = createSignal<Error | null>(null);
  const [remoteTracks, setRemoteTracks] = createSignal<MediaStreamTrack[]>([]);

  const off = [
    client.on("state", value => setState(value)),
    client.on("error", value => setError(value)),
    client.on("track", event => setRemoteTracks(current => [...current, event.track]))
  ];
  onSettled(() => () => { off.forEach(remove => remove()); client.disconnect(); });

  return {
    client, state, error, remoteTracks,
    connect(args: ConnectOptions) { setError(null); return client.connect(args); },
    publishMicrophone(args?: { constraints?: MediaStreamConstraints }) { return client.publishMicrophone(args); },
    publishMediaStream(stream: MediaStream) { return client.publishMediaStream(stream); },
    publishVideo(args?: { constraints?: MediaStreamConstraints }) { return client.publishVideo(args); },
    leave() { return client.leave(); },
    disconnect() { client.disconnect(); setRemoteTracks([]); }
  };
}

export { EVoiceKitClient } from "@e-voice-kit/client";
