import Link from 'next/link';
import './landing.css';

const DOWNLOAD_URL = 'https://update.lyrics.rxlab.app/LyricStudio.dmg';

// Original example on a 12-beat grid: [text, start beat, length, stressed].
const EN: [string, number, number, boolean][] = [
  ['We', 0, 1, false], ['write', 1, 1, true], ['our', 2, 1, false], ['names', 3, 2, true],
  ['a', 5, 1, false], ['cross', 6, 2, true], ['the', 8, 1, false], ['sky', 9, 3, true],
];
const ZH: [string, number, number][] = [
  ['把', 0, 1], ['我', 1, 1], ['们', 2, 1], ['的', 3, 1], ['名', 4, 1], ['字', 5, 1],
  ['写', 6, 1], ['满', 7, 1], ['夜', 8, 2], ['空', 10, 2],
];

const SPECIMEN = [
  {code: 'EN', note: 'Original', text: 'Same soul. New language.', face: 'display'},
  {code: 'ZH', note: 'Mandarin', text: '同样的灵魂，新的语言。', face: 'cjk'},
  {code: 'ES', note: 'Spanish', text: 'Misma alma. Nuevo idioma.', face: 'serif'},
  {code: 'JA', note: 'Japanese', text: '同じ魂、新しい言葉。', face: 'cjk'},
  {code: 'FR', note: 'French', text: 'Même âme. Nouvelle langue.', face: 'display'},
  {code: 'KO', note: 'Korean', text: '같은 영혼, 새로운 언어.', face: 'cjk'},
] as const;

const TRACKS = [
  {side: 'A1', name: 'Translate', title: 'Meaning meets melody.', body: 'Shape translations around rhythm, rhyme, and the voice behind every line.', href: '/share'},
  {side: 'A2', name: 'Listen', title: 'Stay in the song.', body: 'Play linked recordings with Apple Music while you read the words in a new light.', href: '/discover'},
  {side: 'B1', name: 'Connect', title: 'A world of interpretations.', body: 'Discover public translations. Star the ones that stay with you. See the effort behind each version.', href: '/discover'},
  {side: 'B2', name: 'Direct', title: 'Lyric videos, shot by shot.', body: 'Storyboard, lip sync and render a music video from the words you translated.', href: '#video'},
];

// Each storyboard frame covers three beats of the rhythm map above.
const SHOTS = [
  {scene: '01', time: '00:42.0', shot: 'Wide · push in', en: 'We write our', zh: '把我们'},
  {scene: '02', time: '00:43.4', shot: 'Medium · handheld', en: 'names, a—', zh: '的名字'},
  {scene: '03', time: '00:45.1', shot: 'Pan right', en: '—cross the', zh: '写满夜'},
  {scene: '04', time: '00:46.8', shot: 'Close · rack focus', en: 'sky.', zh: '空'},
];

const STEPS = [
  {index: '01', title: 'Time', body: 'Time every word against the recording. Karaoke timings become the sync points for the edit.'},
  {index: '02', title: 'Design', body: 'Design characters and scenes. An AI director you choose generates artwork for every shot.'},
  {index: '03', title: 'Storyboard', body: 'Lay numbered scenes along the song, then split and re-edit shots right in the player.'},
  {index: '04', title: 'Lip sync', body: 'Match each singer’s mouth to the vocal with models that run on your Mac.'},
  {index: '05', title: 'Render', body: 'Preview at 1080p with animated word highlights, then export an MP4 up to 4K.'},
  {index: '06', title: 'Publish', body: 'Upload alongside your translation. Shared pages stream it adaptively, in sync with the lyrics.'},
];

const SPECS = [
  {value: '3840×2160', label: 'Maximum export'},
  {value: '30 fps', label: 'Default frame rate'},
  {value: 'On-device', label: 'Rendering & lip sync'},
  {value: 'HLS', label: 'Adaptive playback'},
];

// Deterministic audio track for the edit timeline.
const AUDIO = Array.from({length: 72}, (_, index) => +(.18 + .82 * Math.abs(Math.sin(index * .55) * Math.cos(index * .13))).toFixed(3));

function Frame({scene}: {scene: string}) {
  return <svg className="lx-frame-art" viewBox="0 0 160 90" aria-hidden>
    {scene === '01' && <>
      <circle cx="104" cy="60" r="24" className="is-red"/>
      <rect x="0" y="60" width="160" height="30" className="is-ink"/>
      <line x1="0" y1="60" x2="160" y2="60" className="is-line"/>
      <line x1="18" y1="30" x2="58" y2="30" className="is-thin"/><line x1="30" y1="38" x2="74" y2="38" className="is-thin"/>
    </>}
    {scene === '02' && <>
      <path d="M22 26 C 46 8, 70 40, 96 20" className="is-dash"/>
      <circle cx="104" cy="44" r="11" className="is-paper"/>
      <path d="M80 90 C 82 64, 126 64, 128 90 Z" className="is-paper"/>
      <rect x="14" y="70" width="34" height="3" className="is-red"/>
    </>}
    {scene === '03' && <>
      <rect x="14" y="34" width="16" height="56" className="is-paper"/>
      <rect x="40" y="18" width="22" height="72" className="is-red"/>
      <rect x="72" y="44" width="14" height="46" className="is-paper"/>
      <rect x="96" y="28" width="20" height="62" className="is-paper is-dim"/>
      <path d="M118 14 h28 m-7 -6 l7 6 l-7 6" className="is-arrow"/>
    </>}
    {scene === '04' && <>
      <circle cx="80" cy="42" r="22" className="is-red"/>
      <circle cx="90" cy="36" r="20" className="is-ink"/>
      {[[18, 18], [34, 52], [128, 22], [140, 58], [116, 70], [26, 74], [60, 14]].map(([x, y]) => <circle key={`${x}-${y}`} cx={x} cy={y} r="1.6" className="is-paper"/>)}
    </>}
    <rect x="44" y="80" width="72" height="3" rx="1.5" className="is-subtitle"/>
  </svg>;
}

function VideoSection() {
  return <section className="lx-video" id="video">
    <div className="lx-section-head">
      <span className="lx-number">No. 04 — Lyric video</span>
      <h2>From lyric sheet to <em>music video.</em></h2>
    </div>

    <div className="lx-board">
      <ol className="lx-shots">
        {SHOTS.map(shot => <li key={shot.scene} className="lx-shot">
          <div className="lx-shot-frame"><Frame scene={shot.scene}/><span>SC {shot.scene}</span></div>
          <div className="lx-shot-meta"><span>{shot.time}</span><span>{shot.shot}</span></div>
          <p className="lx-shot-lyric"><em>{shot.en}</em> <span lang="zh">{shot.zh}</span></p>
        </li>)}
      </ol>

      <div className="lx-timeline" aria-hidden>
        <span className="lx-track-key">V1</span>
        <div className="lx-track-lane is-video">{SHOTS.map(shot => <i key={shot.scene}>SC {shot.scene}</i>)}</div>
        <span className="lx-track-key">LYR</span>
        <div className="lx-track-lane is-lyrics">
          {EN.map(([word, start, length]) => <i key={word} style={{gridColumn: `${start + 1} / span ${length}`}}>{word}</i>)}
        </div>
        <span className="lx-track-key">A1</span>
        <div className="lx-track-lane is-audio">{AUDIO.map((height, index) => <i key={index} style={{height: `${height * 100}%`}}/>)}</div>
        <span className="lx-playhead"/>
      </div>
    </div>

    <ol className="lx-steps">
      {STEPS.map(step => <li key={step.index}>
        <span className="lx-step-index">{step.index}</span>
        <h3>{step.title}</h3>
        <p>{step.body}</p>
      </li>)}
    </ol>

    <dl className="lx-specs">
      {SPECS.map(spec => <div key={spec.label}><dt>{spec.label}</dt><dd>{spec.value}</dd></div>)}
    </dl>
  </section>;
}

function Sticker() {
  return <svg className="lx-sticker" viewBox="0 0 200 200" aria-hidden>
    <defs><path id="lx-sticker-ring" d="M100,100 m-74,0 a74,74 0 1,1 148,0 a74,74 0 1,1 -148,0"/></defs>
    <circle cx="100" cy="100" r="98" className="lx-sticker-disc"/>
    <g className="lx-sticker-spin">
      <text className="lx-sticker-text">
        <textPath href="#lx-sticker-ring" textLength={2 * Math.PI * 74 - 4} lengthAdjust="spacing">
          Same soul ✱ New language ✱ Same soul ✱ New language ✱
        </textPath>
      </text>
    </g>
    <circle cx="100" cy="100" r="40" className="lx-sticker-core"/>
    <text x="100" y="100" className="lx-sticker-mark" textAnchor="middle" dominantBaseline="central">♪</text>
  </svg>;
}

function RhythmMap() {
  return <figure className="lx-map">
    <figcaption className="lx-map-head"><span>Fig. 1 — Rhythm map</span><span>4/4 · 3 bars</span></figcaption>
    <div className="lx-map-grid">
      <div className="lx-map-bars" aria-hidden><i/><i/><i/></div>
      {Array.from({length: 12}, (_, beat) => <span key={beat} className={`lx-map-beat${beat % 4 === 0 ? ' is-downbeat' : ''}`} style={{gridRow: 1, gridColumn: beat + 2}} aria-hidden>{beat % 4 + 1}</span>)}

      <span className="lx-map-key" style={{gridRow: 2}}>EN</span>
      {EN.map(([word, start, length, stressed]) => <span key={word} className={`lx-map-word${stressed ? ' is-stressed' : ''}`} style={{gridRow: 2, gridColumn: `${start + 2} / span ${length}`}}>{word}</span>)}

      <span className="lx-map-key" style={{gridRow: 3}}>中文</span>
      {ZH.map(([word, start, length]) => <span key={word} className="lx-map-word is-translation" style={{gridRow: 3, gridColumn: `${start + 2} / span ${length}`}}>{word}</span>)}
    </div>
    <p className="lx-map-note">Eight English syllables and ten Chinese characters, landing on the same twelve beats. <span>●</span> marks a stressed syllable. Original example.</p>
  </figure>;
}

export default function Home() {
  return <main className="landing">
    <section className="lx-hero">
      <div className="lx-meta">
        <span>LyricStudio — Liner notes</span>
        <span>Lyric translation for Mac</span>
        <span>EN · 中文 · 日本語 · ES · FR · 한국어</span>
      </div>

      <h1 className="lx-headline">
        <span className="lx-line"><span>Same soul,</span></span>
        <span className="lx-line"><span><em>new</em> language.</span></span>
      </h1>
      <Sticker/>

      <div className="lx-hero-foot">
        <div className="lx-intro">
          <p>Some things get lost in translation. The feeling shouldn’t be one of them.</p>
          <div className="lx-actions">
            <Link className="lx-button" href="/discover">Explore the collection</Link>
            <a className="lx-link" href={DOWNLOAD_URL}>Download for Mac ↓</a>
          </div>
        </div>
        <RhythmMap/>
      </div>
    </section>

    <div className="lx-staff" aria-hidden><i/><i/><i/><i/><i/></div>

    <section className="lx-specimen">
      <div className="lx-section-head">
        <span className="lx-number">No. 02</span>
        <h2>One line, <em>six voices.</em></h2>
      </div>
      <ol className="lx-specimen-list">
        {SPECIMEN.map(row => <li key={row.code} className={`lx-specimen-row is-${row.face}`}>
          <span className="lx-specimen-code"><span>{row.code}</span><span>{row.note}</span></span>
          <span className="lx-specimen-text" lang={row.code.toLowerCase()}>{row.text}</span>
        </li>)}
      </ol>
    </section>

    <section className="lx-tracks">
      <div className="lx-section-head">
        <span className="lx-number">No. 03</span>
        <h2>Tracklist</h2>
      </div>
      <ol className="lx-track-list">
        {TRACKS.map(track => <li key={track.side}>
          <Link className="lx-track" href={track.href}>
            <span className="lx-track-side">{track.side}</span>
            <span className="lx-track-name">{track.name}</span>
            <span className="lx-track-title">{track.title}</span>
            <span className="lx-track-body">{track.body}</span>
            <span className="lx-track-arrow" aria-hidden>↗</span>
          </Link>
        </li>)}
      </ol>
    </section>

    <VideoSection/>

    <section className="lx-quote">
      <blockquote>
        <p>“Lyrics aren’t just text. They’re <em>timing, breath,</em> and <em>rhyme</em> — and a good translation keeps all three.”</p>
      </blockquote>
    </section>

    <section className="lx-closing">
      <span className="lx-number">Fin.</span>
      <h2>Translate the<br/><em>feeling.</em></h2>
      <div className="lx-closing-foot">
        <p>Write it in the Mac app. Share a page where every line plays beside the original.</p>
        <div className="lx-actions">
          <a className="lx-button is-ink" href={DOWNLOAD_URL}>Download for Mac</a>
          <Link className="lx-link" href="/share">Share from the Mac app →</Link>
        </div>
      </div>
    </section>
  </main>;
}
