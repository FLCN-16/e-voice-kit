import { useCallback, useEffect, useRef, useState } from "react";
import { EVoiceKitClient, type ClientOptions, type ConnectOptions } from "@e-voice-kit/client";

/** React hook around EVoiceKitClient. Keep tokenProvider stable (for example with useCallback). */
export function useEVoiceKit(options: ClientOptions) {
  const clientRef = useRef<EVoiceKitClient | null>(null);
  const [state, setState] = useState<"disconnected" | "connecting" | "connected">("disconnected");
  const [error, setError] = useState<Error | null>(null);
  const [remoteTracks, setRemoteTracks] = useState<MediaStreamTrack[]>([]);
  if (!clientRef.current) clientRef.current = new EVoiceKitClient(options);
  const client = clientRef.current;

  useEffect(() => {
    const offState = client.on("state", value => setState(value));
    const offError = client.on("error", value => setError(value));
    const offTrack = client.on("track", event => setRemoteTracks(current => [...current, event.track]));
    return () => { offState(); offError(); offTrack(); client.disconnect(); };
  }, [client]);

  const connect = useCallback((args: ConnectOptions) => { setError(null); return client.connect(args); }, [client]);
  const publishMicrophone = useCallback((args?: { constraints?: MediaStreamConstraints }) => client.publishMicrophone(args), [client]);
  const disconnect = useCallback(() => { client.disconnect(); setRemoteTracks([]); }, [client]);
  return { client, state, error, remoteTracks, connect, publishMicrophone, disconnect };
}

export { EVoiceKitClient } from "@e-voice-kit/client";
