"use client";

import Link from 'next/link';
import AuthNavigation from './auth-navigation';
import {useEffect, useState} from 'react';

export default function SiteHeader() {
  const [compact, setCompact] = useState(false);

  useEffect(() => {
    // Separate thresholds prevent the shrinking header from toggling itself
    // as the browser adjusts the page's scroll position.
    const update = () => setCompact(previous => previous ? window.scrollY > 16 : window.scrollY > 96);
    update();
    window.addEventListener('scroll', update, {passive: true});
    return () => window.removeEventListener('scroll', update);
  }, []);

  return <header className={`site-header${compact ? ' is-compact' : ''}`}>
    <Link className="brand" href="/" aria-label="LyricStudio home"><img src="/icon.png" alt=""/><span className="brand-name">LyricStudio</span></Link>
    <nav aria-label="Main navigation">
      <Link className="nav-item" href="/discover" aria-label="Discover" title="Discover">
        <svg className="nav-icon" viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="m15.5 8.5-2 5-5 2 2-5z"/></svg>
        <span className="nav-label">Discover</span>
      </Link>
      <a className="nav-item" href="https://update.lyrics.rxlab.app/LyricStudio.dmg" aria-label="Download for Mac" title="Download for Mac">
        <svg className="nav-icon" viewBox="0 0 24 24" aria-hidden="true"><path d="M12 4v11m-4.5-4.5L12 15l4.5-4.5M5 19h14"/></svg>
        <span className="nav-label">Download for Mac</span>
      </a>
      <AuthNavigation/>
    </nav>
  </header>;
}
