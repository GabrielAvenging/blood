// Shared filtered-noise and swept-sine Web Audio voice helpers.
const noiseCaches = new WeakMap<BaseAudioContext, Map<string, AudioBuffer>>()

export function noiseBuffer(ac: BaseAudioContext, seconds: number, seed?: number): AudioBuffer {
  let map = noiseCaches.get(ac)
  if (!map) noiseCaches.set(ac, map = new Map())
  const key = `${seconds}:${seed ?? ""}`
  const hit = map.get(key)
  if (hit) return hit
  const buf = ac.createBuffer(1, Math.ceil(ac.sampleRate * seconds), ac.sampleRate)
  const data = buf.getChannelData(0)
  let s = seed ?? 0
  for (let i = 0; i < data.length; i++) {
    if (seed !== undefined) {
      // Deterministic LCG so OfflineAudioContext measurements are repeatable.
      s = (Math.imul(s, 1664525) + 1013904223) >>> 0
      data[i] = (s / 2147483648) - 1
    } else {
      data[i] = Math.random() * 2 - 1
    }
  }
  map.set(key, buf)
  return buf
}

export function panTo(ac: BaseAudioContext, pan: number, out: AudioNode, limit = 1, deadzone = 0): AudioNode {
  const clamped = Math.max(-limit, Math.min(limit, pan))
  if (Math.abs(clamped) < deadzone || typeof ac.createStereoPanner !== "function") return out
  const p = ac.createStereoPanner()
  p.pan.value = clamped
  p.connect(out)
  return p
}

export function swell(ac: BaseAudioContext, dest: AudioNode, t: number, peak: number, attack: number, length: number, linear = false): GainNode {
  const g = ac.createGain()
  g.gain.setValueAtTime(0.0001, t)
  if (linear) g.gain.linearRampToValueAtTime(peak, t + attack)
  else g.gain.exponentialRampToValueAtTime(Math.max(0.0002, peak), t + attack)
  g.gain.exponentialRampToValueAtTime(0.0001, t + length)
  g.connect(dest)
  return g
}

export function tone(ac: BaseAudioContext, out: AudioNode, t: number, from: number, to: number, length: number, pad = 0.008) {
  const o = ac.createOscillator()
  o.type = "sine"
  o.frequency.setValueAtTime(Math.max(40, from), t)
  o.frequency.exponentialRampToValueAtTime(Math.max(40, to), t + length)
  o.connect(out)
  o.start(t)
  o.stop(t + length + pad)
}

export function air(ac: BaseAudioContext, out: AudioNode, t: number, from: number, to: number, q: number, length: number, offset: number, buffer: AudioBuffer, pad = 0.008) {
  const src = ac.createBufferSource()
  const band = ac.createBiquadFilter()
  src.buffer = buffer
  band.type = "bandpass"
  band.Q.value = q
  band.frequency.setValueAtTime(Math.max(80, from), t)
  band.frequency.exponentialRampToValueAtTime(Math.max(80, to), t + length)
  src.connect(band).connect(out)
  src.start(t, offset, length + pad)
}

export function nextHeat(heat: number, last: number, now: number, decay: number, step: number): number {
  return Math.min(1, heat * Math.exp((last - now) / decay) + step)
}
