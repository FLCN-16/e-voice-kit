class G711UlawCaptureProcessor extends AudioWorkletProcessor {
  constructor() {
    super();
    this.phase = 0;
    this.sum = 0;
    this.count = 0;
    this.frame = [];
  }

  process(inputs, outputs) {
    const input = inputs[0]?.[0];
    const output = outputs[0]?.[0];
    if (output) output.fill(0);
    if (!input) return true;

    for (let i = 0; i < input.length; i += 1) {
      this.sum += input[i];
      this.count += 1;
      this.phase += 8000;

      if (this.phase >= sampleRate) {
        this.phase -= sampleRate;
        const pcm = Math.max(-32768, Math.min(32767, Math.round((this.sum / this.count) * 32767)));
        this.frame.push(this.toUlaw(pcm));
        this.sum = 0;
        this.count = 0;

        if (this.frame.length === 160) {
          const packet = Uint8Array.from(this.frame);
          this.port.postMessage(packet.buffer, [packet.buffer]);
          this.frame = [];
        }
      }
    }

    return true;
  }

  toUlaw(sample) {
    const sign = sample < 0 ? 0x80 : 0;
    let magnitude = Math.min(Math.abs(sample), 32635) + 0x84;
    let exponent;
    if (magnitude > 0x3fff) exponent = 7;
    else if (magnitude > 0x1fff) exponent = 6;
    else if (magnitude > 0x0fff) exponent = 5;
    else if (magnitude > 0x07ff) exponent = 4;
    else if (magnitude > 0x03ff) exponent = 3;
    else if (magnitude > 0x01ff) exponent = 2;
    else if (magnitude > 0x00ff) exponent = 1;
    else exponent = 0;
    const mantissa = (magnitude >> (exponent + 3)) & 0x0f;
    return (~(sign | (exponent << 4) | mantissa)) & 0xff;
  }
}

registerProcessor("g711-ulaw-capture", G711UlawCaptureProcessor);
