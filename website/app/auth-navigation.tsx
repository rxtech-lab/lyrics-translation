'use client';

import {useEffect, useState} from 'react';
import {useRouter} from 'next/navigation';

export default function AuthNavigation() {
  const router = useRouter();
  const [signedIn, setSignedIn] = useState(false);

  useEffect(() => {
    const controller = new AbortController();
    let pending = false;

    async function checkSession() {
      if (pending) return;
      pending = true;
      try {
        const response = await fetch('/api/auth/session', {cache: 'no-store', signal: controller.signal});
        if (response.ok) {
          const session = await response.json();
          if (!controller.signal.aborted) setSignedIn(session.signedIn === true);
        }
      } catch {
        // A transient failure can be retried on focus.
      } finally {
        pending = false;
      }
    }

    const refresh = () => {
      if (document.visibilityState !== 'visible' || pending) return;
      void checkSession();
      // Shared lyric pages render the current visitor's star state on the server.
      if (window.location.pathname.startsWith('/s/')) router.refresh();
    };
    void checkSession();
    window.addEventListener('focus', refresh);
    document.addEventListener('visibilitychange', refresh);
    return () => {
      controller.abort();
      window.removeEventListener('focus', refresh);
      document.removeEventListener('visibilitychange', refresh);
    };
  }, [router]);

  return signedIn
    ? <span className="pill nav-item" role="status" aria-label="Signed in" title="Signed in">
      <svg className="nav-icon" viewBox="0 0 24 24" aria-hidden="true"><circle cx="10" cy="8" r="4"/><path d="M3 20c0-3.6 3.1-6 7-6 1.4 0 2.7.3 3.8.9M15 18l2 2 4-4"/></svg>
      <span className="nav-label">Signed in ✓</span>
    </span>
    : <a href="/api/auth/login" className="pill nav-item" aria-label="Sign in to like" title="Sign in to like">
      <svg className="nav-icon" viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="8" r="4"/><path d="M4 20c0-3.6 3.6-6 8-6s8 2.4 8 6"/></svg>
      <span className="nav-label">Sign in to like ↗</span>
    </a>;
}
