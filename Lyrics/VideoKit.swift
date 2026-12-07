import Foundation

/// The motion kit saved with every storyboarded video as src/kit.tsx. It stages each planned shot from its own
/// artwork: camera, parallax, per-layer motion, effects and the transition into the shot. The director writes the lyrics on top.
enum VideoKit {
    static let cameras = ["push-in", "pull-out", "pan-left", "pan-right", "tilt-up", "tilt-down", "crane-up", "orbit", "dolly-zoom", "follow", "roll", "snap-zoom", "handheld", "drift"]
    static let transitions = ["cut", "dissolve", "flash", "whip-left", "whip-right", "slide-up", "zoom-through", "spin", "iris", "wipe", "light-leak", "glitch"]
    static let effects = ["petals", "leaves", "snow", "rain", "embers", "dust", "sparkles", "bubbles", "confetti", "stars", "hearts", "shapes", "bokeh",
                          "rays", "spotlights", "flare", "light-leak", "fog", "film", "speed-lines", "rings", "neon-frame", "echo", "panels", "glitch", "wash", "vignette", "letterbox", "lyric-shake"]
    static let motions = ["still", "breathe", "sway", "float", "bounce", "spin", "grow", "drift-left", "drift-right", "rise", "fall",
                          "enter-left", "enter-right", "enter-bottom", "pass-left", "pass-right"]
    static let lyricAreas = ["bottom", "top", "left", "right", "center"]

    static let source = #"""
    // Motion kit: stages every storyboard shot. `<Stage t={t}/>` draws the picture; lyrics go on top of it.
    import React from 'react';
    import {AbsoluteFill, Easing, Freeze, Img, OffthreadVideo, random, staticFile, useCurrentFrame, useVideoConfig} from 'remotion';
    import song from './song.json';
    import {storyboard} from './storyboard';

    export type Layer = {src: string; role: 'background' | 'midground' | 'subject' | 'foreground'; motion: string; x: number; y: number; height: number;
      aspect: number; edges: string}; // edges: sides where the artwork itself is cropped, e.g. "b" or "lb"
    export type Shot = {id: string; start: number; end: number; title: string; camera: string; transition: string; energy: number;
      effects: readonly string[]; lyrics: string; layers: readonly Layer[]; clip?: string;
      /** A singing still: copies of its frame with its mouths painted, and one base-36 digit per frame from `start` saying which shows. */
      mouths?: {files: readonly string[]; fps: number; start: number; track: string}};
    /** p: progress through the shot (0–1). pulse: 0–1, jumps on each sung word and decays. */
    export type Cue = {t: number; p: number; shot: Shot; pulse: number};

    export const shots = storyboard.shots as readonly Shot[];
    export const palette = storyboard.palette as readonly string[];
    export const color = (i: number) => palette.length ? palette[((i % palette.length) + palette.length) % palette.length] : '#ffffff';
    export const clamp01 = (v: number) => Math.max(0, Math.min(1, v));
    export const mix = (a: number, b: number, p: number) => a + (b - a) * p;
    export const ease = Easing.bezier(0.45, 0, 0.2, 1);
    const out = Easing.out(Easing.exp), inOut = Easing.inOut(Easing.cubic);
    const frac = (v: number) => v - Math.floor(v);
    const alpha = (hex: string, a: number) => {
      const h = hex.replace('#', ''), n = parseInt(h.length === 3 ? h.split('').map(c => c + c).join('') : h.slice(0, 6), 16);
      return Number.isFinite(n) ? `rgba(${(n >> 16) & 255}, ${(n >> 8) & 255}, ${n & 255}, ${Math.round(clamp01(a) * 1000) / 1000})` : `rgba(255, 255, 255, ${clamp01(a)})`;
    };

    const wordPulse = (elapsed: number) => elapsed > 0 && elapsed < 1
      ? clamp01(1.35 * (1 - Math.exp(-elapsed * 30)) * Math.exp(-elapsed * 4.5)) : 0;

    /** Rises on each sung word and decays, so light and particles move with the vocal. */
    export const pulseAt = (t: number) => {
      let value = 0;
      for (const line of song.lines as any[]) {
        if (t < line.start || t > line.end + 1) continue;
        for (const w of line.words) {
          value = Math.max(value, wordPulse(t - w.start));
        }
      }
      return value;
    };
    export const shotAt = (t: number): Shot => {
      let found = shots[0];
      for (const s of shots) if (t >= s.start) found = s;
      return found;
    };
    /** Free space the plan keeps clear for lyrics, in 1920×1080 pixels. */
    export const lyricArea = (shot: Shot) => {
      switch (shot.lyrics) {
        case 'top': return {left: 170, top: 130, width: 1580, height: 300, align: 'center'};
        case 'left': return {left: 120, top: 250, width: 860, height: 580, align: 'left'};
        case 'right': return {left: 940, top: 250, width: 860, height: 580, align: 'right'};
        case 'center': return {left: 210, top: 300, width: 1500, height: 480, align: 'center'};
        default: return {left: 170, top: 660, width: 1580, height: 290, align: 'center'};
      }
    };

    // ---- Camera ----

    type Pose = {x: number; y: number; z: number; r: number; tilt: number; back: number; front: number};
    const cameraAt = (shot: Shot, p: number, t: number): Pose => {
      const a = 0.65 + 0.6 * shot.energy;
      const e = mix(p, ease(clamp01(p)), 0.45); // still moving at both cuts
      const pose: Pose = {x: 9 * Math.sin(t * 0.43), y: 6 * Math.cos(t * 0.37), z: 1.02, r: 0.25 * Math.sin(t * 0.29), tilt: 0, back: 1, front: 1};
      switch (shot.camera) {
        case 'push-in': pose.z += 0.26 * a * e; break;
        case 'pull-out': pose.z += 0.28 * a * (1 - e); break;
        case 'pan-left': pose.x += 170 * a * (e * 2 - 1); pose.z += 0.05; break;
        case 'pan-right': pose.x -= 170 * a * (e * 2 - 1); pose.z += 0.05; break;
        case 'tilt-up': pose.y += 110 * a * (e * 2 - 1); pose.z += 0.06; break;
        case 'tilt-down': pose.y -= 110 * a * (e * 2 - 1); pose.z += 0.06; break;
        case 'crane-up': pose.y += mix(-130, 70, e) * a; pose.z += 0.2 * (1 - e) * a; break;
        case 'orbit': pose.x += 190 * a * (1 - e * 2); pose.tilt = 7 * a * (1 - e * 2); pose.r += 1.1 * (e * 2 - 1); pose.z += 0.08; break;
        case 'dolly-zoom': pose.z += 0.04 * e; pose.back = 1 + 0.34 * a * e; pose.front = 1 - 0.05 * e; break;
        case 'follow': pose.x += 70 * a * (1 - e * 2); pose.back = 1.12; pose.z += 0.04; break;
        case 'roll': pose.r += 3.4 * a * (e * 2 - 1); pose.z += 0.08 + 0.1 * e; break;
        case 'snap-zoom': pose.z += 0.05 * e + 0.24 * a * out(clamp01((p - 0.42) * (shot.end - shot.start) / 0.7)); break;
        case 'handheld':
          pose.x += 13 * Math.sin(t * 1.31) + 8 * Math.sin(t * 2.17 + 1); pose.y += 9 * Math.cos(t * 1.57) + 6 * Math.sin(t * 2.43);
          pose.r += 0.5 * Math.sin(t * 1.13); pose.z += 0.05 + 0.07 * e; break;
        default: pose.x += 45 * (e * 2 - 1); pose.z += 0.09 * e;
      }
      return pose;
    };

    // Depth: how much of the camera's travel and zoom each plane takes.
    const DEPTH = {background: {move: 0.36, zoom: 0.55}, midground: {move: 0.68, zoom: 0.8}, subject: {move: 1, zoom: 1}, foreground: {move: 1.85, zoom: 1.7}};

    const planeTransform = (layer: Layer, shot: Shot, p: number, t: number) => {
      const pose = cameraAt(shot, p, t), d = DEPTH[layer.role] ?? DEPTH.subject;
      const back = layer.role === 'background';
      const follow = back && shot.camera === 'follow' ? 2.6 : 1;
      const zoom = (1 + (pose.z - 1) * d.zoom) * (back ? pose.back : layer.role === 'subject' ? pose.front : 1);
      return {x: pose.x * d.move * follow, y: pose.y * d.move, scale: zoom, r: pose.r * (back ? 1 : 0.8), tilt: pose.tilt * (back ? 0.35 : 1)};
    };

    /** What the camera zooms towards: the upper body of the main subject, or the centre of the frame. */
    const focusOf = (shot: Shot) => {
      const main = shot.layers.find(l => l.role === 'subject');
      if (!main) return {x: 960, y: 540};
      const h = main.height * 1080, cy = main.edges.includes('b') ? Math.max(main.y * 1080, 1230 - h / 2) : main.y * 1080;
      return {x: mix(960, Math.max(300, Math.min(1620, main.x * 1920)), 0.6), y: Math.max(150, Math.min(760, cy - h * 0.34))};
    };

    /** Smallest plate scale that keeps the frame covered for the whole move. */
    const coverScale = (layer: Layer, shot: Shot) => {
      let need = 1.06;
      for (let i = 0; i <= 8; i++) {
        const q = -0.12 + i * 0.155, at = planeTransform(layer, shot, q, mix(shot.start, shot.end, q));
        const a = Math.abs(at.r) * Math.PI / 180;
        const w = Math.cos(a) + Math.sin(a) * 9 / 16 + 2 * (Math.abs(at.x) + 12) / 1920, h = Math.cos(a) + Math.sin(a) * 16 / 9 + 2 * (Math.abs(at.y) + 10) / 1080;
        need = Math.max(need, Math.max(w, h) + Math.abs(at.tilt) * 0.012);
      }
      return need;
    };

    /** Artwork that is cut off at a side of its own image stays against that side of the frame, so it cannot travel away from it. */
    const motionOf = ({motion, edges}: Layer) => {
      const l = edges.includes('l'), r = edges.includes('r');
      switch (motion) {
        case 'spin': return edges ? 'sway' : motion;
        case 'pass-left': return l || r ? 'drift-left' : motion;
        case 'pass-right': return l || r ? 'drift-right' : motion;
        case 'enter-left': return !r ? motion : l ? 'breathe' : 'enter-right';
        case 'enter-right': return !l ? motion : r ? 'breathe' : 'enter-left';
        case 'enter-bottom': return edges.includes('t') ? 'breathe' : motion;
        default: return motion;
      }
    };
    const layerMotion = (layer: Layer, shot: Shot, p: number, t: number, pulse: number, seed: number) => {
      const a = 0.7 + 0.6 * shot.energy, s = t + seed * 2.3, enter = out(clamp01((t - shot.start + 0.2) / 1.3));
      let x = 0, y = 0, r = 0, sx = 1, sy = 1;
      switch (motionOf(layer)) {
        case 'still': break;
        case 'sway': r = 1.5 * a * Math.sin(s * 1.05); x = 7 * Math.sin(s * 0.8); break;
        case 'float': y = 20 * a * Math.sin(s * 0.95); x = 13 * Math.sin(s * 0.6); r = 1.6 * Math.sin(s * 0.7); break;
        case 'bounce': y = -24 * a * pulse; sy = 1 + 0.016 * pulse; sx = 1 - 0.008 * pulse; r = 0.9 * Math.sin(s * 1.4); break;
        case 'spin': r = (t - shot.start) * 14 * a; break;
        case 'grow': sx = sy = 1 + 0.2 * a * clamp01(p); break;
        case 'drift-left': x = mix(130, -130, p) * a; y = 8 * Math.sin(s * 0.8); break;
        case 'drift-right': x = mix(-130, 130, p) * a; y = 8 * Math.sin(s * 0.8); break;
        case 'rise': y = mix(120, -90, p) * a; break;
        case 'fall': y = mix(-120, 90, p) * a; r = 3 * Math.sin(s * 0.7); break;
        case 'enter-left': x = -1300 * (1 - enter) + 24 * p; break;
        case 'enter-right': x = 1300 * (1 - enter) - 24 * p; break;
        case 'enter-bottom': y = 1000 * (1 - enter) - 14 * p; break;
        case 'pass-left': x = mix(1500, -1500, p); break;
        case 'pass-right': x = mix(-1500, 1500, p); break;
      }
      if (layer.role === 'subject' && layer.motion !== 'still') sy *= 1 + 0.007 * Math.sin(s * 1.7);
      return {x, y, r, sx, sy};
    };

    const Plate: React.FC<{layer: Layer; shot: Shot; p: number; t: number}> = ({layer, shot, p, t}) => {
      const at = planeTransform(layer, shot, p, t), f = focusOf(shot);
      return <Img src={staticFile('scenes/' + layer.src)} style={{position: 'absolute', left: 0, top: 0, width: 1920, height: 1080, objectFit: 'cover',
        transform: `translate(${f.x - 960}px, ${f.y - 540}px) scale(${Math.max(1, at.scale)}) translate(${960 - f.x}px, ${540 - f.y}px) perspective(1900px) translate(${at.x}px, ${at.y}px) rotateY(${at.tilt}deg) rotate(${at.r}deg) scale(${coverScale(layer, shot)})`}}/>;
    };

    type Box = {h: number; cx: number; cy: number};
    const spins = (layer: Layer) => ['spin', 'float'].includes(motionOf(layer));
    /** Zoom around the shared focus so planes separate as the camera moves. The image scales about its own origin, so place that point. */
    const cutoutPose = (layer: Layer, shot: Shot, box: Box, p: number, t: number, pulse: number, seed: number) => {
      const at = planeTransform(layer, shot, p, t), own = layerMotion(layer, shot, p, t, pulse, seed), f = focusOf(shot);
      const oy = box.cy + (spins(layer) ? 0 : box.h * 0.38);
      return {x: (box.cx - f.x) * (at.scale - 1) + at.x + own.x, y: (oy - f.y) * (at.scale - 1) + at.y + own.y, oy,
        tilt: at.tilt, r: at.r + own.r, sx: at.scale * own.sx, sy: at.scale * own.sy};
    };

    /** How far each side of a cutout reaches into the frame at worst during the shot. Negative: it stays outside. */
    const gapsOf = (layer: Layer, shot: Shot, box: Box, seed: number) => {
      const w = box.h * layer.aspect, span = Math.max(0.1, shot.end - shot.start), safe = 14, gap = {l: -1e6, r: -1e6, t: -1e6, b: -1e6};
      for (let i = 0; i < 28; i++) {
        const t = shot.start - 0.6 + (span + 1.2) * (i >> 1) / 13, pose = cutoutPose(layer, shot, box, (t - shot.start) / span, t, i % 2, seed);
        const r = pose.r * Math.PI / 180, tilt = pose.tilt * Math.PI / 180;
        const corner = (u: number, v: number) => {
          const a = u * w * pose.sx, b = (box.cy + v * box.h - pose.oy) * pose.sy, x = a * Math.cos(r) - b * Math.sin(r), y = a * Math.sin(r) + b * Math.cos(r);
          const k = 1700 / (1700 + x * Math.sin(tilt));
          return {x: box.cx + (x * Math.cos(tilt) + pose.x) * k, y: pose.oy + (y + pose.y) * k};
        };
        const tl = corner(-0.5, -0.5), tr = corner(0.5, -0.5), bl = corner(-0.5, 0.5), br = corner(0.5, 0.5);
        gap.l = Math.max(gap.l, tl.x + safe, bl.x + safe); gap.r = Math.max(gap.r, 1920 + safe - tr.x, 1920 + safe - br.x);
        gap.t = Math.max(gap.t, tl.y + safe, tr.y + safe); gap.b = Math.max(gap.b, 1080 + safe - bl.y, 1080 + safe - br.y);
      }
      return gap;
    };

    /** The planned position, adjusted so that a side where the artwork is cut off never shows inside the frame. Fixed for the whole shot. */
    const boxes = new Map<string, Box>();
    const boxOf = (layer: Layer, shot: Shot, seed: number): Box => {
      const key = [shot.id, layer.src, layer.motion, seed].join('|'), known = boxes.get(key);
      if (known) return known;
      const box = {h: layer.height * 1080, cx: layer.x * 1920, cy: layer.y * 1080}, planned = box.h;
      const [l, r, t, b] = ['l', 'r', 't', 'b'].map(side => layer.edges.includes(side));
      for (let i = 0; layer.edges && i < 8; i++) {
        // Cut off at opposite sides: it has to span the frame. Otherwise figures grow a little at the base, and
        // foregrounds at the side, before they move outwards, so more of them stays in view.
        let gap = gapsOf(layer, shot, box, seed);
        const missing = Math.max(t && b ? gap.t + gap.b : 0, l && r ? (gap.l + gap.r) / layer.aspect : 0);
        if (missing > 0) box.h = Math.min(planned * 3, box.h + missing);
        else {
          const side = layer.role === 'foreground' && l !== r ? (l ? gap.l : gap.r) / layer.aspect : 0;
          const more = Math.max(0, Math.min(planned * 1.35 - box.h, Math.max(b && !t ? gap.b : 0, side)));
          box.h += more; if (b && !t) box.cy += more / 2; if (l !== r) box.cx += (l ? -1 : 1) * more * layer.aspect / 2;
        }
        gap = gapsOf(layer, shot, box, seed);
        if (t && gap.t > 0) box.cy -= gap.t; else if (b && gap.b > 0) box.cy += gap.b;
        if (l && gap.l > 0) box.cx -= gap.l; else if (r && gap.r > 0) box.cx += gap.r;
      }
      boxes.set(key, box);
      return box;
    };

    const Cutout: React.FC<{layer: Layer; shot: Shot; p: number; t: number; pulse: number; seed: number; shift?: number; style?: React.CSSProperties}> =
      ({layer, shot, p, t, pulse, seed, shift = 0, style}) => {
      const box = boxOf(layer, shot, seed), {h, cx, cy} = box, w = h * layer.aspect, pose = cutoutPose(layer, shot, box, p, t, pulse, seed);
      return <Img src={staticFile('scenes/' + layer.src)} style={{position: 'absolute', left: cx - w / 2, top: cy - h / 2, width: w, height: h, objectFit: 'contain',
        transformOrigin: spins(layer) ? '50% 50%' : '50% 88%',
        transform: `perspective(1700px) translate(${pose.x + shift}px, ${pose.y}px) rotateY(${pose.tilt}deg) rotate(${pose.r}deg) scale(${pose.sx}, ${pose.sy})`, ...style}}/>;
    };

    /** Moving colour field for shots without a painted plate. */
    const Backdrop: React.FC<{t: number; index: number}> = ({t, index}) => <AbsoluteFill style={{backgroundColor: color(index), overflow: 'hidden'}}>
      {[0, 1, 2, 3].map(i => { const d = 1500 + 260 * i; return <div key={i} style={{position: 'absolute', left: 960 + 760 * Math.sin(t * (0.31 + i * 0.07) + i * 2.1 + index) - d / 2, top: 540 + 420 * Math.cos(t * (0.27 + i * 0.06) + i * 1.3) - d / 2, width: d, height: d,
        background: `radial-gradient(circle closest-side, ${alpha(color(index + i + 1), 0.85)} 0%, ${alpha(color(index + i + 1), 0.3)} 55%, ${alpha(color(index + i + 1), 0)} 100%)`}}/>; })}
    </AbsoluteFill>;

    // ---- Effects ----

    type Flake = {n: number; life: number; size: [number, number]; from: [number, number]; travel: [number, number]; sway: number; spin: number; glow?: boolean; shape: string; tint?: string[]};
    const FLAKES: Record<string, Flake> = {
      petals: {n: 34, life: 7.5, size: [14, 40], from: [-0.15, 1.1], travel: [520, 1400], sway: 90, spin: 260, shape: 'petal', tint: ['#ffc4d6', '#ff9fbd', '#ffe1ea']},
      leaves: {n: 24, life: 8, size: [20, 54], from: [-0.15, 1.1], travel: [640, 1400], sway: 110, spin: 320, shape: 'leaf', tint: ['#e08a2e', '#c4552a', '#f0c04a']},
      snow: {n: 60, life: 9, size: [4, 16], from: [0, 1.1], travel: [-160, 1300], sway: 60, spin: 0, shape: 'dot', tint: ['#ffffff']},
      embers: {n: 46, life: 5.5, size: [3, 10], from: [0, 1], travel: [190, -1250], sway: 80, spin: 0, glow: true, shape: 'glow', tint: ['#ffb054', '#ff7a2f', '#ffe0a0']},
      dust: {n: 40, life: 12, size: [3, 9], from: [0, 1], travel: [150, -280], sway: 70, spin: 0, glow: true, shape: 'glow', tint: ['#fff3d6']},
      sparkles: {n: 34, life: 2.6, size: [14, 46], from: [0, 1], travel: [0, -60], sway: 10, spin: 70, glow: true, shape: 'star', tint: ['#ffffff', '#fff2c0']},
      bubbles: {n: 26, life: 8, size: [16, 64], from: [0, 1], travel: [60, -1300], sway: 60, spin: 0, shape: 'circle', tint: ['#ffffff']},
      confetti: {n: 64, life: 4.6, size: [14, 32], from: [0, 1], travel: [90, 1450], sway: 90, spin: 620, shape: 'paper'},
      stars: {n: 22, life: 5.5, size: [26, 82], from: [0, 1], travel: [0, -420], sway: 40, spin: 130, shape: 'five'},
      hearts: {n: 20, life: 5.5, size: [28, 84], from: [0, 1], travel: [0, -900], sway: 60, spin: 40, shape: 'heart'},
      shapes: {n: 18, life: 9, size: [40, 130], from: [0, 1], travel: [120, -520], sway: 60, spin: 170, shape: 'geo'},
    };
    // Centred on the origin, 100 units wide. One SVG holds every flake: per-element clip paths are slow here.
    const CUTS: Record<string, string> = {
      petal: 'M0 50C-34 34 -52 4 -38 -28C-28 -50 -8 -44 0 -30C8 -44 28 -50 38 -28C52 4 34 34 0 50Z',
      leaf: 'M-50 0C-28 -34 18 -36 50 0C18 36 -28 34 -50 0Z',
      paper: 'M-50 -26L50 -26L50 26L-50 26Z',
      star: 'M0 -50L8 -8L50 0L8 8L0 50L-8 8L-50 0L-8 -8Z',
      five: 'M0 -47L12 -13L48 -12L19 10L29 45L0 24L-29 45L-19 10L-48 -12L-12 -13Z',
      heart: 'M0 42C-38 12 -48 -6 -42 -25C-36 -44 -11 -46 0 -26C11 -46 36 -44 42 -25C48 -6 38 12 0 42Z',
      triangle: 'M0 -46L46 38L-46 38Z',
    };
    const Flakes: React.FC<Cue & {kind: string}> = ({kind, t, shot, pulse}) => {
      const f = FLAKES[kind], n = Math.round(f.n * (0.55 + 0.55 * shot.energy)), tint = f.tint ?? palette;
      const items = Array.from({length: n}, (_, i) => {
        const k = `${shot.id}${kind}${i}`, near = random(k + 'z'), life = f.life * mix(1.35, 0.65, near) / (0.8 + 0.4 * shot.energy);
        const q = frac(t / life + random(k + 'q')), size = mix(f.size[0], f.size[1], near * near);
        const down = f.travel[1] > 600, up = f.travel[1] < -600;
        const x0 = mix(f.from[0], f.from[1], random(k + 'x')) * 1920, y0 = down ? -80 : up ? 1160 : random(k + 'y') * 1180 - 40;
        const x = x0 + f.travel[0] * q * mix(0.6, 1.2, near) + f.sway * Math.sin(t * mix(0.6, 1.5, random(k + 's')) + i), y = y0 + f.travel[1] * q;
        const shown = (down || up ? Math.min(1, q * 8, (1 - q) * 8) : Math.sin(Math.PI * q)) * mix(0.55, 1, near) * (f.glow ? mix(0.7, 1, pulse) : 1);
        const turn = f.spin * (random(k + 'r') - 0.5) * 2 * q + (f.spin ? i * 47 : 0);
        const flip = f.spin > 200 ? Math.cos(t * mix(1.6, 4, random(k + 'f')) + i) : 1;
        return {x, y, size, turn, flip: Math.abs(flip) < 0.15 ? 0.15 : flip, shown: clamp01(shown), c: tint[i % tint.length]};
      }).filter(o => o.shown > 0.01);
      if (f.shape === 'glow') return <>{items.map((o, i) => <div key={i} style={{position: 'absolute', left: o.x - o.size * 1.5, top: o.y - o.size * 1.5, width: o.size * 3, height: o.size * 3, opacity: o.shown,
        background: `radial-gradient(circle closest-side, ${o.c} 0%, ${alpha(o.c, 0.55)} 28%, ${alpha(o.c, 0)} 100%)`}}/>)}</>;
      return <AbsoluteFill><svg width={1920} height={1080} viewBox="0 0 1920 1080">{items.map((o, i) => {
        const geo = f.shape === 'geo' ? ['dot', 'circle', 'triangle', 'paper'][i % 4] : f.shape;
        if (geo === 'dot') return <circle key={i} cx={o.x} cy={o.y} r={o.size / 2} fill={o.c} fillOpacity={o.shown}/>;
        if (geo === 'circle') return <circle key={i} cx={o.x} cy={o.y} r={o.size / 2} fill={o.c} fillOpacity={f.shape === 'geo' ? 0 : 0.08 * o.shown} stroke={o.c} strokeWidth={Math.max(1.5, o.size / (f.shape === 'geo' ? 9 : 22))} strokeOpacity={o.shown}/>;
        return <path key={i} d={CUTS[geo]} transform={`translate(${o.x.toFixed(2)} ${o.y.toFixed(2)}) rotate(${o.turn.toFixed(2)}) scale(${(o.size / 100 * o.flip).toFixed(4)} ${(o.size / 100).toFixed(4)})`} fill={o.c} fillOpacity={o.shown}/>;
      })}</svg></AbsoluteFill>;
    };

    const Rain: React.FC<Cue> = ({t, shot}) => <AbsoluteFill style={{transform: 'rotate(9deg) scale(1.2)'}}>
      {Array.from({length: Math.round(60 + 50 * shot.energy)}, (_, i) => {
        const near = random('rain' + i), q = frac(t / mix(0.95, 0.5, near) + random('rq' + i)), h = mix(60, 210, near);
        return <div key={i} style={{position: 'absolute', left: random('rx' + i) * 2000 - 40, top: q * 1500 - 260, width: mix(1, 3, near), height: h, opacity: mix(0.22, 0.6, near),
          background: 'linear-gradient(180deg, rgba(205, 228, 255, 0) 0%, rgba(225, 240, 255, 0.95) 100%)'}}/>;
      })}
    </AbsoluteFill>;

    // Light has no outline: every glow below fades to nothing at its edge, and stays faint enough to keep the picture readable.
    const Bokeh: React.FC<Cue> = ({t, shot, pulse}) => <>{Array.from({length: 14}, (_, i) => {
      const k = shot.id + 'b' + i, size = mix(90, 260, random(k)), c = i % 3 ? color(i) : '#fff0d0';
      return <div key={i} style={{position: 'absolute', left: random(k + 'x') * 1980 - size / 2 + 60 * Math.sin(t * 0.23 + i), top: random(k + 'y') * 1080 - size / 2 - 40 * Math.sin(t * 0.19 + i * 2),
        width: size, height: size, mixBlendMode: 'screen', opacity: 0.15 + 0.07 * Math.sin(t * 0.9 + i) + 0.08 * pulse,
        background: `radial-gradient(circle closest-side, ${alpha(c, 0.9)} 0%, ${alpha(c, 0.6)} 45%, ${alpha(c, 0)} 100%)`}}/>;
    })}</>;

    const Rays: React.FC<Cue> = ({t, shot, pulse}) => {
      const side = random(shot.id + 'side') > 0.5 ? 1 : -1;
      return <AbsoluteFill style={{mixBlendMode: 'screen', opacity: 0.5 + 0.3 * pulse}}>{Array.from({length: 7}, (_, i) =>
        <div key={i} style={{position: 'absolute', left: side > 0 ? 1400 : 220, top: -320, width: 220 + 140 * random('w' + i), height: 2100, transformOrigin: '50% 0%',
          opacity: 0.35 + 0.35 * Math.sin(t * (0.5 + i * 0.13) + i * 1.7), transform: `rotate(${side * (12 + i * 10 + 3 * Math.sin(t * 0.24 + i))}deg)`,
          background: 'radial-gradient(ellipse 50% 66% at 50% 34%, rgba(255, 240, 205, 0.55) 0%, rgba(255, 226, 170, 0) 100%)'}}/>)}</AbsoluteFill>;
    };

    const Spotlights: React.FC<Cue> = ({t, pulse}) => <AbsoluteFill style={{mixBlendMode: 'screen'}}><svg width={1920} height={1080} viewBox="0 0 1920 1080">
      <defs>{[0, 1, 2, 3].map(i => <linearGradient key={i} id={'beam' + i} x1="0" y1="0" x2="0" y2="1"><stop offset="0" stopColor={color(i)} stopOpacity={0.95}/><stop offset="0.95" stopColor={color(i)} stopOpacity={0}/></linearGradient>)}</defs>
      {[0, 1, 2, 3].map(i => <path key={i} d="M-18 0L18 0L220 1500L-220 1500Z" fill={`url(#beam${i})`} fillOpacity={clamp01(0.32 + 0.4 * pulse)}
        transform={`translate(${300 + i * 440} -160) rotate(${(24 * Math.sin(t * (0.75 + i * 0.12) + i * 1.8)).toFixed(3)})`}/>)}
    </svg></AbsoluteFill>;

    const Flare: React.FC<Cue> = ({t, p, pulse}) => {
      const x = mix(420, 1500, clamp01(p)), y = 330 + 30 * Math.sin(t * 0.4), glow = 0.65 + 0.35 * pulse;
      return <AbsoluteFill style={{mixBlendMode: 'screen', opacity: glow}}>
        <div style={{position: 'absolute', left: x - 1100, top: y - 14, width: 2200, height: 28, background: 'radial-gradient(ellipse 50% 50% at 50% 50%, rgba(190, 222, 255, 0.6) 0%, rgba(110, 180, 255, 0) 100%)'}}/>
        <div style={{position: 'absolute', left: x - 330, top: y - 330, width: 660, height: 660, background: 'radial-gradient(circle closest-side, rgba(255, 246, 220, 0.95) 0%, rgba(255, 205, 130, 0.35) 24%, rgba(255, 190, 110, 0) 100%)'}}/>
        {[0.45, 0.8, 1.25, 1.6].map((k, i) => <div key={i} style={{position: 'absolute', left: x + (960 - x) * 2 * k - 60 - i * 22, top: y + (540 - y) * 2 * k - 60 - i * 22, width: 120 + i * 44, height: 120 + i * 44,
          opacity: 0.16, background: `radial-gradient(circle closest-side, ${['#8fd0ff', '#ffd08f', '#b9ffd8', '#ffa9c9'][i]} 0%, ${alpha(['#8fd0ff', '#ffd08f', '#b9ffd8', '#ffa9c9'][i], 0)} 100%)`}}/>)}
      </AbsoluteFill>;
    };

    const LightLeak: React.FC<{t: number; amount: number}> = ({t, amount}) => <AbsoluteFill style={{mixBlendMode: 'screen', opacity: amount, overflow: 'hidden'}}>
      {['255, 120, 40', '255, 60, 110', '255, 205, 90'].map((c, i) => <div key={i} style={{position: 'absolute', left: -900 + 1500 * frac(t * 0.13 + i * 0.37) * 1.5, top: -500 + 260 * Math.sin(t * 0.5 + i * 2), width: 1500, height: 1900,
        background: `radial-gradient(ellipse 48% 48% at 50% 50%, rgba(${c}, 0.85) 0%, rgba(${c}, 0) 100%)`}}/>)}</AbsoluteFill>;

    const Fog: React.FC<Cue & {front?: boolean}> = ({t, front}) => <>{[0, 1, 2].map(i => <div key={i} style={{position: 'absolute', width: 2300, height: 620,
      left: -190 + (front ? 260 : 150) * Math.sin(t * (0.11 + i * 0.04) + i * 2), top: 560 + i * 110, opacity: front ? 0.07 : 0.12, // six banks overlap near the floor
      background: 'radial-gradient(ellipse 50% 50% at 50% 50%, rgba(226, 234, 246, 0.85) 0%, rgba(226, 234, 246, 0) 100%)'}}/>)}</>;

    const Film: React.FC<Cue> = ({t}) => {
      const tick = Math.floor(t * 14);
      return <AbsoluteFill>
        <AbsoluteFill style={{backgroundColor: '#1a1208', opacity: 0.035 + 0.045 * random('fl' + tick)}}/>
        {Array.from({length: 26}, (_, i) => { const s = 1.5 + 4 * random('gs' + tick + i); return <div key={i} style={{position: 'absolute', left: random('gx' + tick + i) * 1920, top: random('gy' + tick + i) * 1080,
          width: s, height: s, borderRadius: s, opacity: 0.35, backgroundColor: i % 2 ? '#fff6e0' : '#120c06'}}/>; })}
        {[0, 1].map(i => <div key={'s' + i} style={{position: 'absolute', left: 1920 * random('sc' + Math.floor(t * 2.4) + i), top: 0, width: 1.5, height: 1080, opacity: 0.15, backgroundColor: '#fff6e0'}}/>)}
      </AbsoluteFill>;
    };

    const SpeedLines: React.FC<Cue> = ({t, shot, pulse}) => {
      const tick = Math.floor(t * 11), n = 46;
      return <AbsoluteFill style={{opacity: 0.4 + 0.45 * pulse}}><svg width={1920} height={1080} viewBox="0 0 1920 1080">
        {Array.from({length: n}, (_, i) => {
          const a = (i + random(`sl${tick}${i}`)) / n * Math.PI * 2, w = 0.006 + 0.013 * random(`sw${tick}${i}`), r = 560 + 260 * random(`sr${tick}${i}`) - 90 * shot.energy;
          const at = (angle: number, radius: number) => `${960 + Math.cos(angle) * radius * 1.35} ${540 + Math.sin(angle) * radius}`;
          return <path key={i} d={`M${at(a, r)}L${at(a - w, 1500)}L${at(a + w, 1500)}Z`} fill="#ffffff"/>;
        })}</svg></AbsoluteFill>;
    };

    const Rings: React.FC<Cue> = ({t, shot}) => <AbsoluteFill>{[0, 1, 2, 3].map(i => {
      const q = frac(t / 3.2 + i / 4), r = 120 + 1150 * q;
      return <div key={i} style={{position: 'absolute', left: 960 - r, top: 560 - r, width: r * 2, height: r * 2, borderRadius: r, opacity: 0.6 * (1 - q) * Math.min(1, q * 6), border: `${mix(16, 2, q)}px solid ${color(i + shots.indexOf(shot))}`}}/>;
    })}</AbsoluteFill>;

    const NeonFrame: React.FC<Cue> = ({t, shot, pulse}) => {
      const open = out(clamp01((t - shot.start) / 0.9));
      // Glow is nested outlines: a blurred box-shadow at this size costs seconds per frame.
      return <>{[0, 1].map(i => { const m = mix(420, 46 + i * 34, open) - 8 * pulse; return [0, 1, 2, 3].map(g => { const o = g * 5; return <div key={i + '-' + g} style={{position: 'absolute', left: m * 1.25 - o, top: m - o, width: 1920 - m * 2.5 + o * 2, height: 1080 - m * 2 + o * 2, borderRadius: 26 + o,
        opacity: open * (0.7 + 0.3 * Math.sin(t * 3 + i * 2)) * [1, 0.3, 0.16, 0.08][g], border: `${5 + o * 2}px solid ${color(i + 1)}`}}/>; }); })}</>;
    };

    const Glitch: React.FC<{t: number; amount: number}> = ({t, amount}) => {
      const tick = Math.floor(t * 18);
      return amount < 0.04 ? null : <AbsoluteFill>{Array.from({length: 12}, (_, i) => {
        const h = 6 + 70 * random(`gh${tick}${i}`), w = 260 + 1500 * random(`gw${tick}${i}`);
        return <div key={i} style={{position: 'absolute', left: random(`gl${tick}${i}`) * 1920 - w / 2, top: random(`gt${tick}${i}`) * 1080, width: w, height: h, mixBlendMode: i % 3 ? 'difference' : 'screen',
          opacity: amount * 0.8, backgroundColor: i % 3 ? color(i) : '#00e5ff'}}/>;
      })}</AbsoluteFill>;
    };

    /** Three slanted panels that slide in over the middle of the shot with tighter framings of it. */
    const Panels: React.FC<Cue> = ({t, p, shot, pulse}) => {
      const plate = shot.layers.find(l => l.role === 'background'), subject = shot.layers.find(l => l.role === 'subject');
      const span = shot.end - shot.start, shown = Math.min(inOut(clamp01((p - 0.3) * span / 0.7)), inOut(clamp01((0.8 - p) * span / 0.6)));
      if (shown <= 0 || !plate) return null;
      return <>{[0, 1, 2].map(i => {
        const x = i * 640, y = (1 - clamp01(shown * 1.35 - i * 0.17)) * 1180 * (i % 2 ? -1 : 1), zoom = [1.5, 2.05, 1.65][i] + 0.12 * p;
        if (Math.abs(y) > 1060) return null; // a clip with nothing on screen fails to render
        const focus = subject ? subject.x * 1920 : 960, tall = subject ? Math.max(200, subject.y * 1080 - subject.height * 1080 * [0.12, 0.3, 0.02][i]) : 540;
        return <AbsoluteFill key={i} style={{overflow: 'hidden', transform: `translate(0px, ${y}px)`, clipPath: `polygon(${x + (i ? 70 : -10)}px 0px, ${x + 640 + (i < 2 ? 56 : 10)}px 0px, ${x + 640 - (i < 2 ? 70 : -10)}px 1080px, ${x - (i ? 56 : 10)}px 1080px)`}}>
          <AbsoluteFill style={{backgroundColor: color(i + 1)}}/>
          <AbsoluteFill style={{opacity: 0.55, transform: `scale(${zoom * 0.8})`}}><Plate layer={plate} shot={shot} p={p} t={t}/></AbsoluteFill>
          {subject ? <AbsoluteFill style={{transformOrigin: `${focus}px ${tall}px`, transform: `translate(${x + 320 - focus}px, ${540 - tall}px) scale(${zoom})`}}><Cutout layer={{...subject, motion: 'bounce'}} shot={shot} p={p} t={t} pulse={pulse} seed={i}/></AbsoluteFill> : null}
        </AbsoluteFill>;
      })}</>;
    };

    const Behind: React.FC<Cue & {kind: string}> = ({kind, ...cue}) => {
      switch (kind) {
        case 'rays': return <Rays {...cue}/>;
        case 'spotlights': return <Spotlights {...cue}/>;
        case 'bokeh': return <Bokeh {...cue}/>;
        case 'fog': return <Fog {...cue}/>;
        case 'rings': return <Rings {...cue}/>;
        case 'shapes': case 'stars': case 'hearts': return <Flakes kind={kind} {...cue}/>;
        default: return null;
      }
    };
    const InFront: React.FC<Cue & {kind: string}> = ({kind, ...cue}) => {
      const {t, p, shot, pulse} = cue;
      switch (kind) {
        case 'petals': case 'leaves': case 'snow': case 'embers': case 'dust': case 'sparkles': case 'bubbles': case 'confetti': return <Flakes kind={kind} {...cue}/>;
        case 'rain': return <Rain {...cue}/>;
        case 'fog': return <Fog front {...cue}/>;
        case 'flare': return <Flare {...cue}/>;
        case 'light-leak': return <LightLeak t={t} amount={0.28 + 0.25 * Math.sin(t * 0.7) + 0.2 * pulse}/>;
        case 'film': return <Film {...cue}/>;
        case 'speed-lines': return <SpeedLines {...cue}/>;
        case 'neon-frame': return <NeonFrame {...cue}/>;
        case 'panels': return <Panels {...cue}/>;
        case 'glitch': return <Glitch t={t} amount={pulse > 0.55 ? (pulse - 0.55) * 1.5 * (frac(t / 2.7) < 0.3 ? 1 : 0) : 0}/>;
        case 'wash': return <AbsoluteFill style={{mixBlendMode: 'soft-light', opacity: 0.45 + 0.2 * pulse, background: `linear-gradient(${(t * 16) % 360}deg, ${color(shots.indexOf(shot))} 0%, ${color(shots.indexOf(shot) + 1)} 100%)`}}/>;
        case 'vignette': return <AbsoluteFill style={{background: 'radial-gradient(ellipse 78% 82% at 50% 50%, rgba(0, 0, 0, 0) 55%, rgba(0, 0, 0, 0.62) 100%)'}}/>;
        case 'letterbox': { const h = 96 * inOut(clamp01((p + 0.02) * (shot.end - shot.start) / 1.1)); return <><div style={{position: 'absolute', left: 0, top: 0, width: 1920, height: h, backgroundColor: '#000'}}/><div style={{position: 'absolute', left: 0, top: 1080 - h, width: 1920, height: h, backgroundColor: '#000'}}/></>; }
        default: return null;
      }
    };

    // ---- Shots and cuts ----

    /** The painted mouth of a singing still at song time t; the closed mouth outside its track. */
    const mouthAt = (shot: Shot, t: number) => {
      const m = shot.mouths;
      if (!m || !m.files.length) return null;
      const i = Math.floor((t - m.start) * m.fps), k = i >= 0 && i < m.track.length ? parseInt(m.track[i], 36) || 0 : 0;
      return m.files[Math.max(0, Math.min(m.files.length - 1, k))];
    };

    export type Overlays = Record<string, (cue: Cue) => React.ReactNode>;
    // During a transition hold the boundary frame outside the shot. Both players
    // decode the same song-relative source frame, even while scrubbing backwards.
    const Clip: React.FC<{shot: Shot; file: string}> = ({shot, file}) => {
      const frame = useCurrentFrame(), {fps} = useVideoConfig();
      const first = Math.ceil(shot.start * fps), end = Math.ceil(shot.end * fps);
      const sourceFrame = Math.max(0, Math.min(frame - first, end - first - 1));
      return <Freeze frame={sourceFrame}><OffthreadVideo src={staticFile('scenes/' + file)} muted
        style={{width: '100%', height: '100%', objectFit: 'cover'}}/></Freeze>;
    };
    const ShotView: React.FC<{shot: Shot; t: number; pulse: number; overlays?: Overlays}> = ({shot, t, pulse, overlays}) => {
      const p = (t - shot.start) / Math.max(0.1, shot.end - shot.start), cue: Cue = {t, p, shot, pulse};
      const frameStyle: React.CSSProperties = {overflow: 'hidden', backgroundColor: '#000'};
      if (shot.effects.includes('lyric-shake')) {
        // Picture-only videos carry word starts separately so the stage can sync without displaying lyrics.
        const starts = (song as {pictureWordStarts?: number[]}).pictureWordStarts;
        const strength = starts ? starts.reduce((v, start) => Math.max(v, wordPulse(t - start)), 0) : pulse;
        if (strength > 0) {
          const x = 8 * strength * Math.sin(45 * t), y = 5 * strength * Math.cos(39 * t);
          frameStyle.transform = `translate(${x}px, ${y}px) scale(${1 + 0.02 * strength})`;
        }
      }
      if (shot.clip) return <AbsoluteFill style={frameStyle}>
        <Clip shot={shot} file={shot.clip}/>{overlays?.[shot.id]?.(cue)}
      </AbsoluteFill>;
      const plate = shot.layers.find(l => l.role === 'background'), subjects = shot.layers.filter(l => l.role === 'subject'), mouth = mouthAt(shot, t);
      const draw = (role: string) => shot.layers.map((l, i) => l.role === role ? <Cutout key={i} layer={l} shot={shot} p={p} t={t} pulse={pulse} seed={i}/> : null);
      return <AbsoluteFill style={frameStyle}>
        {plate ? <Plate layer={mouth ? {...plate, src: mouth} : plate} shot={shot} p={p} t={t}/> : <Backdrop t={t} index={shots.indexOf(shot)}/>}
        {draw('midground')}
        {shot.effects.map(kind => <Behind key={kind} kind={kind} {...cue}/>)}
        {shot.effects.includes('echo') ? subjects.map((l, i) => [2, 1].map(k => <Cutout key={i + '-' + k} layer={l} shot={shot} p={p} t={t - 0.09 * k} pulse={pulse} seed={i}
          shift={(i % 2 ? -1 : 1) * k * (120 + 70 * Math.sin(t * 0.8) + 60 * pulse)} style={{opacity: 0.5 / k, filter: `saturate(0.2) hue-rotate(${k * 80}deg) brightness(${1.5 - k * 0.2})`}}/>)) : null}
        {draw('subject')}
        {draw('foreground')}
        {shot.effects.map(kind => <InFront key={kind} kind={kind} {...cue}/>)}
        {overlays?.[shot.id]?.(cue)}
      </AbsoluteFill>;
    };

    const LENGTH: Record<string, number> = {cut: 0, dissolve: 1.1, flash: 0.5, 'whip-left': 0.55, 'whip-right': 0.55, 'slide-up': 0.65, 'zoom-through': 0.75, spin: 0.7, iris: 0.9, wipe: 0.75, 'light-leak': 1, glitch: 0.45};
    const cutLength = (shot: Shot, previous?: Shot) => !previous ? 0 : Math.min(LENGTH[shot.transition] ?? 0.8, (shot.end - shot.start) * 0.6, (previous.end - previous.start) * 0.6);

    const Scrim: React.FC<{t: number}> = ({t}) => {
      const tone: Record<string, string> = {bottom: 'linear-gradient(0deg, rgba(4, 5, 14, 0.78) 0%, rgba(4, 5, 14, 0.5) 24%, rgba(4, 5, 14, 0) 58%)', top: 'linear-gradient(180deg, rgba(4, 5, 14, 0.72) 0%, rgba(4, 5, 14, 0.42) 26%, rgba(4, 5, 14, 0) 56%)',
        left: 'linear-gradient(90deg, rgba(4, 5, 14, 0.74) 0%, rgba(4, 5, 14, 0.46) 32%, rgba(4, 5, 14, 0) 62%)', right: 'linear-gradient(270deg, rgba(4, 5, 14, 0.74) 0%, rgba(4, 5, 14, 0.46) 32%, rgba(4, 5, 14, 0) 62%)',
        center: 'radial-gradient(ellipse 62% 56% at 50% 50%, rgba(4, 5, 14, 0.62) 0%, rgba(4, 5, 14, 0) 100%)'};
      const shot = shotAt(t), previous = shots[shots.indexOf(shot) - 1], q = previous ? ease(clamp01((t - shot.start) / 0.5)) : 1;
      return <>{previous && q < 1 && previous.lyrics !== shot.lyrics ? <AbsoluteFill style={{opacity: 1 - q, background: tone[previous.lyrics] ?? tone.bottom}}/> : null}
        <AbsoluteFill style={{opacity: previous && previous.lyrics === shot.lyrics ? 1 : q, background: tone[shot.lyrics] ?? tone.bottom}}/></>;
    };

    /** The whole picture at song time `t`. `overlays` adds your own drawing to a shot by id; `scrim={false}` removes the shading behind lyrics. */
    export const Stage: React.FC<{t: number; overlays?: Overlays; scrim?: boolean}> = ({t, overlays, scrim = true}) => {
      const pulse = pulseAt(t);
      let index = 0;
      for (let i = 0; i < shots.length; i++) if (t >= shots[i].start - cutLength(shots[i], shots[i - 1]) / 2) index = i;
      const shot = shots[index], previous = shots[index - 1], length = cutLength(shot, previous);
      if (!shot) return null;
      const q = length > 0 ? clamp01((t - shot.start + length / 2) / length) : 1;
      const now = <ShotView key={shot.id} shot={shot} t={t} pulse={pulse} overlays={overlays}/>;
      if (q >= 1 || !previous) return <AbsoluteFill style={{overflow: 'hidden'}}>{now}{scrim ? <Scrim t={t}/> : null}</AbsoluteFill>;
      const before = <ShotView key={previous.id} shot={previous} t={t} pulse={pulse} overlays={overlays}/>, e = inOut(q), bell = Math.sin(Math.PI * q);
      const pair = (a: React.CSSProperties, b: React.CSSProperties) => <><AbsoluteFill style={a}>{before}</AbsoluteFill><AbsoluteFill style={b}>{now}</AbsoluteFill></>;
      let picture: React.ReactNode;
      switch (shot.transition) {
        case 'whip-left': case 'whip-right': {
          // Trailing copies smear the move; a real blur costs seconds per frame.
          const side = shot.transition === 'whip-left' ? -1 : 1;
          picture = [0, 1, 2].map(k => { const x = side * (1920 * e - k * 95 * bell); return <AbsoluteFill key={k} style={{opacity: 1 / (k + 1)}}>
            <AbsoluteFill style={{transform: `translate(${x}px, 0px)`}}>{before}</AbsoluteFill><AbsoluteFill style={{transform: `translate(${x - side * 1920}px, 0px)`}}>{now}</AbsoluteFill></AbsoluteFill>; });
          break;
        }
        case 'slide-up': picture = pair({transform: `translate(0px, ${-1080 * e}px)`}, {transform: `translate(0px, ${1080 * (1 - e)}px)`}); break;
        case 'zoom-through': picture = <><AbsoluteFill style={{transform: `scale(${mix(0.72, 1, e)})`}}>{now}</AbsoluteFill><AbsoluteFill style={{transform: `scale(${1 + 2.2 * e * e})`, opacity: 1 - clamp01((q - 0.3) / 0.5)}}>{before}</AbsoluteFill></>; break;
        case 'spin': picture = pair({transform: `rotate(${34 * e}deg) scale(${1 + 0.9 * bell})`}, {opacity: clamp01((q - 0.35) / 0.3), transform: `rotate(${-34 * (1 - e)}deg) scale(${1 + 0.9 * bell})`}); break;
        case 'iris': picture = pair({transform: `scale(${1 + 0.08 * e})`}, {clipPath: `circle(${Math.max(8, 1130 * e)}px at 960px 540px)`}); break;
        case 'wipe': { const x = mix(-420, 2340, e); picture = <><AbsoluteFill>{before}</AbsoluteFill>{x < -180 ? null : <AbsoluteFill style={{clipPath: `polygon(-10px 0px, ${x + 200}px 0px, ${x - 200}px 1080px, -10px 1080px)`}}>{now}</AbsoluteFill>}
          {[0, 1].map(i => x < -200 || x > 2060 ? null : <AbsoluteFill key={i} style={{backgroundColor: color(i + 1), clipPath: `polygon(${x + 200 + i * 46}px 0px, ${x + 246 + i * 46}px 0px, ${x - 154 + i * 46}px 1080px, ${x - 200 + i * 46}px 1080px)`}}/>)}</>; break; }
        case 'flash': picture = <>{q < 0.5 ? before : now}<AbsoluteFill style={{backgroundColor: '#fffaf0', opacity: 0.78 * Math.pow(bell, 1.6)}}/></>; break;
        case 'glitch': picture = <>{q < 0.5 ? before : now}<Glitch t={t} amount={bell}/></>; break;
        case 'light-leak': picture = <>{pair({}, {opacity: e})}<LightLeak t={t * 3} amount={bell}/></>; break;
        default: picture = pair({transform: `scale(${1 + 0.03 * e})`}, {opacity: e});
      }
      return <AbsoluteFill style={{overflow: 'hidden', backgroundColor: '#000'}}>{picture}{scrim ? <Scrim t={t}/> : null}</AbsoluteFill>;
    };
    """#
}
