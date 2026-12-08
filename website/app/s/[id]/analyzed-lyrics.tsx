'use client';
import {Fragment,useEffect,useState,type CSSProperties} from 'react';
import type {Document} from '@/lib/document';

type Line=Document['lines'][number];
type Rhyme=NonNullable<Line['rhymes']>[number];
const storageKey='lyricstudio.analysis-popover';
type Focus={line:number;rhyme:number|null};

const palette=['#2f5bd0','#c26a12','#2c8a57','#b2408a','#16819f','#d2452f','#6a4fcf','#7f8417'];
const normalize=(word:string)=>word.toLowerCase().replace(/[’‘]/g,"'").replace(/^[^\p{L}\p{N}]+|[^\p{L}\p{N}]+$/gu,'');
/** "me / busy" → {"me","busy"}; multi-word phrases contribute every word. */
const rhymeWords=(r:Rhyme)=>new Set(r.words.split(/[\/,;|]/).flatMap(part=>part.trim().split(/\s+/)).map(normalize).filter(Boolean));
const colorFor=(sound:string)=>{let h=0;for(const c of sound)h=(h*31+c.charCodeAt(0))>>>0;return palette[h%palette.length];};

export default function AnalyzedLyrics({lines,highlighted}:{lines:Document['lines'];highlighted:number[]}) {
 const [focus,setFocus]=useState<Focus|null>(null),[enabled,setEnabled]=useState(true);
 useEffect(()=>{try{if(localStorage.getItem(storageKey)==='off')setEnabled(false);}catch{}},[]);
 const toggle=(on:boolean)=>{setEnabled(on);if(!on)setFocus(null);try{localStorage.setItem(storageKey,on?'on':'off');}catch{}};
 const hasAnalysis=lines.some(l=>(l.moraCount ?? (l.syllables || l.stress?.length || 0))>0 || !!l.rhymes?.length);
 const marked=new Set(highlighted);

 // Words to colour in each line for the hovered line (and, if hovering one row, just that rhyme).
 const highlights=new Map<number,Map<string,string>>();
 if(focus){
  const source=lines[focus.line]?.rhymes||[];
  source.forEach((r,ri)=>{
   if(focus.rhyme!=null&&focus.rhyme!==ri)return;
   const words=rhymeWords(r),color=colorFor(r.sound);
   for(const target of [focus.line,...r.relatedLines.map(n=>n-1)]){
    if(!lines[target])continue;
    const map=highlights.get(target)??new Map<string,string>();
    words.forEach(w=>{if(!map.has(w))map.set(w,color);});
    highlights.set(target,map);
   }
  });
 }
 const related=new Set(focus?(lines[focus.line]?.rhymes||[]).filter((_,ri)=>focus.rhyme==null||focus.rhyme===ri).flatMap(r=>r.relatedLines.map(n=>n-1)).filter(n=>n!==focus.line):[]);

 return <>{hasAnalysis&&<div className="analysis-toggle-bar">
  <label className="analysis-toggle">
   <input type="checkbox" role="switch" checked={enabled} onChange={e=>toggle(e.target.checked)}/>
   <span className="analysis-switch" aria-hidden="true"/>
   <span>Rhythm &amp; rhyme on hover</span>
  </label>
 </div>}
 <div className={`lyrics${enabled?'':' analysis-off'}`}>{lines.map((l,i)=>{
  const rhymes=l.rhymes||[];
  const usesMorae=l.moraCount != null;
  const recorded=l.stress ?? '';
  const stress=usesMorae
   ? (recorded.length===l.moraCount && /^[01]+$/.test(recorded) ? recorded : '')
   : recorded.replace(/[^01]/g,'');
  const count=l.moraCount ?? (l.syllables || stress.length);
  const unit=usesMorae ? (count===1?'mora':'morae') : (count===1?'syllable':'syllables');
  const analyzed=enabled&&(count>0||rhymes.length>0),words=highlights.get(i);
  return <article key={i} id={`line-${i+1}`}
   className={`translation-line${analyzed?' has-analysis':''}${related.has(i)?' is-rhyme-partner':''}${focus?.line===i?' is-analysis-open':''}`}
   style={marked.has(i+1)?{background:'#e0482c14',color:'#171512',borderRadius:8,boxShadow:'inset 3px 0 #e0482c'}:undefined}
   tabIndex={analyzed?0:undefined}
   aria-describedby={analyzed?`analysis-${i+1}`:undefined}
   onMouseEnter={analyzed?()=>setFocus({line:i,rhyme:null}):undefined}
   onMouseLeave={analyzed?()=>setFocus(f=>f?.line===i?null:f):undefined}
   onFocus={analyzed?()=>setFocus(f=>f?.line===i?f:{line:i,rhyme:null}):undefined}
   onBlur={analyzed?e=>{if(!e.currentTarget.contains(e.relatedTarget as Node))setFocus(f=>f?.line===i?null:f);}:undefined}>
   <div className="line-context">
    <span className="line-number">{String(i+1).padStart(2,'0')}</span>
    {(l.speaker||l.section)&&<small>{[l.section,l.speaker].filter(Boolean).join(' · ')}</small>}
    {analyzed&&<span className="analysis-hint" aria-hidden="true">{count>0&&`${count} ${usesMorae?unit:'syl'}`}{count>0&&rhymes.length>0&&' · '}{rhymes.length>0&&`${rhymes.length} rhyme${rhymes.length===1?'':'s'}`}</span>}
   </div>
   <p className="original"><Words text={l.original} colors={words}/></p>
   <p className="translation">{l.translated}</p>
   {analyzed&&<div className="line-analysis" id={`analysis-${i+1}`} role="group" aria-label="Rhythm and rhyme analysis">
    <button type="button" className="analysis-unpin" onClick={e=>{
     e.stopPropagation();
     const article=e.currentTarget.closest('article');
     if(article?.contains(document.activeElement))(document.activeElement as HTMLElement)?.blur();
     setFocus(null);
    }}>Unpin</button>
    {count>0&&<section className="analysis-card meter-card">
     <div className="analysis-card-head"><span><MeterIcon/>Estimated meter</span><span className="analysis-count"><strong>{count}</strong> {unit}</span></div>
     {stress ? <>
      <div className="meter-bars" role="img" aria-label={`${usesMorae?'Estimated mora beats':'Stress pattern'} ${stress}`}>
       {Array.from(stress,(beat,b)=><div key={b} className="meter-beat"><i className={beat==='1'?'is-stressed':''}/><span>{b+1}</span></div>)}
      </div>
      <div className="meter-legend"><span><i className="is-stressed"/>{usesMorae?'Strong beat':'Stressed'}</span><span><i/>{usesMorae?'Weak beat':'Unstressed'}</span></div>
     </>:<p className="analysis-empty">{usesMorae?'No beat estimate yet.':'No stress pattern yet.'}</p>}
    </section>}
    {rhymes.length>0&&<section className="analysis-card rhyme-card">
     <div className="analysis-card-head"><span><LinkIcon/>Original rhymes</span><span className="analysis-count">{rhymes.length}</span></div>
     <ul>{rhymes.map((r,ri)=><li key={ri} style={{'--rhyme':colorFor(r.sound)} as CSSProperties}
      className={focus?.line===i&&focus.rhyme===ri?'is-active':''}
      onMouseEnter={()=>setFocus({line:i,rhyme:ri})} onMouseLeave={()=>setFocus({line:i,rhyme:null})}>
      <code>{r.sound}</code><span className="rhyme-words">{r.words}</span>
      <span className="rhyme-lines">{r.relatedLines.filter(n=>n!==i+1&&lines[n-1]).map(n=><a key={n} href={`#line-${n}`} onFocus={()=>setFocus({line:i,rhyme:ri})}>L{n}</a>)}</span>
     </li>)}</ul>
    </section>}
   </div>}
  </article>;
 })}</div></>;
}

function Words({text,colors}:{text:string;colors?:Map<string,string>}) {
 if(!colors?.size)return <>{text}</>;
 return <>{text.split(/(\s+)/).map((part,k)=>{
  const color=/\s/.test(part)?undefined:colors.get(normalize(part));
  return color?<mark key={k} className="rhyme-mark" style={{'--rhyme':color} as CSSProperties}>{part}</mark>:<Fragment key={k}>{part}</Fragment>;
 })}</>;
}
const MeterIcon=()=><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" aria-hidden="true"><path d="M3 10v4M7 7v10M11 4v16M15 8v8M19 10v4"/></svg>;
const LinkIcon=()=><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d="M10 13a5 5 0 0 0 7.5.5l3-3a5 5 0 0 0-7-7l-1.7 1.7"/><path d="M14 11a5 5 0 0 0-7.5-.5l-3 3a5 5 0 0 0 7 7l1.7-1.7"/></svg>;
