// Video storyboard renderer and music export for the desktop window (ported from ZigveeGUI/VideoStudio.swift).
// Frames are drawn on a canvas and recorded with MediaRecorder in real time; the soundtrack is mixed in with Web Audio.
"use strict";

const STORYBOARD = {
  motions: [["zoom_in", "Ken Burns zoom in"], ["zoom_out", "Ken Burns zoom out"], ["pan_right", "Cinematic pan right"], ["pan_left", "Cinematic pan left"], ["orbit", "Orbital drift"]],
  presets: [
    { id: "launch", name: "Zigvee Launch", aspect: "16:9", motion: "zoom_in", duration: 8, prompt: "Futuristic electric-blue neural studio, glowing glass wave, sleek dark titanium aesthetic, dramatic volumetric rim lighting, smooth cinematic camera push-in" },
    { id: "neon", name: "Neon Flyover", aspect: "16:9", motion: "pan_right", duration: 8, prompt: "Aerial drone flyover of a rain-slicked neon cybernetic skyline at midnight, vibrant magenta and cyan reflections, atmospheric fog, smooth tracking shot" },
    { id: "reel", name: "9:16 Social Reel", aspect: "9:16", motion: "orbit", duration: 6, prompt: "Dynamic golden hour mountain ridge with glowing clouds drifting past alpine peaks, crisp 4K nature cinematography, smooth upward drift" },
    { id: "album", name: "Album Visualizer", aspect: "1:1", motion: "zoom_out", duration: 12, prompt: "Hypnotic cosmic nebula swirling with iridescent indigo and amber plasma waves, seamless loopable music video backdrop" },
  ],
};

function storyboardHue(text) { // FNV-1a, so the same prompt always gives the same colours
  let hash = 0x811c9dc5;
  for (const char of new TextEncoder().encode(text)) hash = Math.imul(hash ^ char, 0x01000193) >>> 0;
  return hash % 360;
}

/// Scale and offset of the picture at progress 0…1. Overscan keeps the edges out of view.
function storyboardCamera(motion, progress) {
  const ease = 0.5 - 0.5 * Math.cos(Math.PI * Math.min(1, Math.max(0, progress)));
  switch (motion) {
    case "zoom_out": return { scale: 1.14 - 0.14 * ease, x: 0, y: 0 };
    case "pan_right": return { scale: 1.04, x: 0.08 - 0.16 * ease, y: 0 };
    case "pan_left": return { scale: 1.04, x: -0.08 + 0.16 * ease, y: 0 };
    case "orbit": return { scale: 1.06, x: 0.05 * Math.cos(2 * Math.PI * ease), y: 0.05 * Math.sin(2 * Math.PI * ease) };
    default: return { scale: 1 + 0.14 * ease, x: 0, y: 0 };
  }
}

function drawStoryboardFrame(context, options, pictures, time) {
  const { width: W, height: H } = context.canvas;
  const { duration, motion, title, hue } = options;
  context.globalAlpha = 1;
  if (!pictures.length) { // no picture: a moving gradient in the prompt's colours
    const sky = context.createLinearGradient(0, 0, W, H);
    sky.addColorStop(0, `hsl(${hue} 70% 14%)`);
    sky.addColorStop(1, `hsl(${(hue + 60) % 360} 75% 30%)`);
    context.fillStyle = sky;
    context.fillRect(0, 0, W, H);
    const camera = storyboardCamera(motion, time / duration);
    for (let i = 0; i < 6; i++) {
      const angle = time * (0.25 + i * 0.07) + i * 1.9;
      const x = W * (0.5 + camera.x * 2 + 0.34 * Math.cos(angle)), y = H * (0.45 + camera.y * 2 + 0.28 * Math.sin(angle * 1.3));
      const radius = Math.min(W, H) * (0.18 + 0.05 * i) * camera.scale;
      const glow = context.createRadialGradient(x, y, 0, x, y, radius);
      glow.addColorStop(0, `hsl(${(hue + i * 28) % 360} 95% 65% / 0.5)`);
      glow.addColorStop(1, "transparent");
      context.fillStyle = glow;
      context.fillRect(0, 0, W, H);
    }
    context.strokeStyle = `hsl(${(hue + 30) % 360} 90% 75% / 0.18)`;
    context.lineWidth = Math.max(1, W / 960);
    context.beginPath();
    for (let i = -8; i <= 8; i++) { context.moveTo(W / 2 + i * W * 0.03, H * 0.72); context.lineTo(W / 2 + i * W * 0.2, H); }
    for (let i = 0; i < 6; i++) { const y = H * (0.72 + 0.28 * Math.pow(((i + time * 0.6) % 6) / 6, 2)); context.moveTo(0, y); context.lineTo(W, y); }
    context.stroke();
  } else {
    context.fillStyle = "#000";
    context.fillRect(0, 0, W, H);
    const slot = duration / pictures.length, fade = Math.min(0.75, slot / 2);
    const current = Math.min(pictures.length - 1, Math.floor(time / slot));
    const draw = (index, alpha) => {
      const picture = pictures[index];
      const camera = storyboardCamera(motion, (time - index * slot + fade) / (slot + fade));
      const scale = Math.max(W / picture.width, H / picture.height) * 1.24 * camera.scale;
      context.globalAlpha = alpha;
      context.drawImage(picture, W / 2 - picture.width * scale / 2 + camera.x * W, H / 2 - picture.height * scale / 2 + camera.y * H, picture.width * scale, picture.height * scale);
    };
    draw(current, 1);
    const toNext = (time - (current + 1) * slot + fade) / fade;
    if (current + 1 < pictures.length && toNext > 0) draw(current + 1, toNext);
    context.globalAlpha = 1;
  }
  if (title) {
    const size = Math.round(Math.min(W, H) * 0.06);
    const shade = context.createLinearGradient(0, H * 0.7, 0, H);
    shade.addColorStop(0, "transparent");
    shade.addColorStop(1, "rgb(0 0 0 / 0.65)");
    context.fillStyle = shade;
    context.fillRect(0, H * 0.7, W, H * 0.3);
    context.globalAlpha = Math.min(1, time / 0.8);
    context.fillStyle = "#fff";
    context.font = `650 ${size}px "Segoe UI", system-ui, sans-serif`;
    context.fillText(title, W * 0.06, H * 0.9, W * 0.88);
  }
  const edge = Math.min(1, time / 0.4, Math.max(0, (duration - time) / 0.4)); // fade in from and out to black
  context.globalAlpha = 1 - edge;
  context.fillStyle = "#000";
  if (edge < 1) context.fillRect(0, 0, W, H);
  context.globalAlpha = 1;
}

/// options: { duration, motion, title, hue, width, height, fps }. Resolves to { blob, ext }.
async function renderStoryboard(options, pictures, soundtrack, onProgress, signal) {
  const canvas = document.createElement("canvas");
  canvas.width = options.width;
  canvas.height = options.height;
  const context = canvas.getContext("2d");
  const type = ["video/mp4;codecs=avc1.64002a,mp4a.40.2", "video/mp4", "video/webm;codecs=vp9,opus", "video/webm"].find((t) => MediaRecorder.isTypeSupported(t));
  if (!type) throw new Error("This window cannot record video.");
  drawStoryboardFrame(context, options, pictures, 0);
  const stream = canvas.captureStream(options.fps);
  let audio = null;
  let source = null;
  if (soundtrack) {
    audio = new AudioContext();
    source = audio.createBufferSource();
    source.buffer = await audio.decodeAudioData(await soundtrack.arrayBuffer());
    source.loop = source.buffer.duration < options.duration;
    const gain = audio.createGain();
    const output = audio.createMediaStreamDestination();
    source.connect(gain).connect(output);
    gain.gain.setValueAtTime(1, audio.currentTime + Math.max(0, options.duration - 1));
    gain.gain.linearRampToValueAtTime(0, audio.currentTime + options.duration);
    stream.addTrack(output.stream.getAudioTracks()[0]);
  }
  const recorder = new MediaRecorder(stream, { mimeType: type, videoBitsPerSecond: Math.max(4e6, options.width * options.height * 6) });
  const chunks = [];
  recorder.ondataavailable = (event) => { if (event.data.size) chunks.push(event.data); };
  const stopped = new Promise((resolve, reject) => { recorder.onstop = resolve; recorder.onerror = (event) => reject(event.error || new Error("Recording failed.")); });
  recorder.start(1000);
  if (audio) { await audio.resume(); source.start(); }
  const started = performance.now();
  await new Promise((resolve) => {
    // A timer, not requestAnimationFrame: it keeps running (slower) while the window is in the background.
    const timer = setInterval(() => {
      const time = (performance.now() - started) / 1000;
      if (time >= options.duration || signal.aborted) { clearInterval(timer); resolve(); return; }
      drawStoryboardFrame(context, options, pictures, time);
      onProgress(time / options.duration);
    }, 1000 / options.fps);
  });
  recorder.stop();
  await stopped;
  stream.getTracks().forEach((track) => track.stop());
  if (audio) await audio.close();
  if (signal.aborted) throw new Error("Cancelled.");
  return { blob: new Blob(chunks, { type: type.split(";")[0] }), ext: type.startsWith("video/mp4") ? "mp4" : "webm" };
}

/// Applies fade-in / fade-out and returns 16-bit WAV.
async function exportWithFades(blob, fadeIn, fadeOut) {
  const probe = new AudioContext();
  const input = await probe.decodeAudioData(await blob.arrayBuffer());
  await probe.close();
  const offline = new OfflineAudioContext(input.numberOfChannels, input.length, input.sampleRate);
  const source = offline.createBufferSource();
  source.buffer = input;
  const gain = offline.createGain();
  const into = Math.min(fadeIn, input.duration), out = Math.min(fadeOut, input.duration - into);
  gain.gain.setValueAtTime(into > 0 ? 0 : 1, 0);
  if (into > 0) gain.gain.linearRampToValueAtTime(1, into);
  if (out > 0) { gain.gain.setValueAtTime(1, input.duration - out); gain.gain.linearRampToValueAtTime(0, input.duration); }
  source.connect(gain).connect(offline.destination);
  source.start();
  return encodeWav(await offline.startRendering());
}
function encodeWav(audio) {
  const channels = audio.numberOfChannels, frames = audio.length, size = frames * channels * 2;
  const view = new DataView(new ArrayBuffer(44 + size));
  const text = (at, value) => [...value].forEach((c, i) => view.setUint8(at + i, c.charCodeAt(0)));
  text(0, "RIFF"); view.setUint32(4, 36 + size, true); text(8, "WAVEfmt ");
  view.setUint32(16, 16, true); view.setUint16(20, 1, true); view.setUint16(22, channels, true);
  view.setUint32(24, audio.sampleRate, true); view.setUint32(28, audio.sampleRate * channels * 2, true);
  view.setUint16(32, channels * 2, true); view.setUint16(34, 16, true); text(36, "data"); view.setUint32(40, size, true);
  const data = [];
  for (let c = 0; c < channels; c++) data.push(audio.getChannelData(c));
  let at = 44;
  for (let i = 0; i < frames; i++) for (let c = 0; c < channels; c++) { view.setInt16(at, Math.max(-1, Math.min(1, data[c][i])) * 32767, true); at += 2; }
  return new Blob([view], { type: "audio/wav" });
}
