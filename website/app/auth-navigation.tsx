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
    ? <span className="pill" role="status">Signed in ✓</span>
    : <a href="/api/auth/login" className="pill">Sign in to like ↗</a>;
}
