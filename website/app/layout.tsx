import './style.css';
import SiteHeader from './site-header';
import type {Metadata} from 'next';
import {Bricolage_Grotesque, IBM_Plex_Mono, Newsreader} from 'next/font/google';

const display = Bricolage_Grotesque({subsets: ['latin'], axes: ['wdth', 'opsz'], variable: '--font-display', display: 'swap'});
const serif = Newsreader({subsets: ['latin'], style: ['normal', 'italic'], axes: ['opsz'], variable: '--font-serif', display: 'swap'});
const mono = IBM_Plex_Mono({subsets: ['latin'], weight: ['400', '500'], variable: '--font-mono', display: 'swap'});

export const metadata: Metadata = {
  metadataBase: new URL(process.env.SITE_URL || 'http://localhost:3000'),
  title: {default: 'LyricStudio — Words in motion', template: '%s · LyricStudio'},
  description: 'Translate the feeling. Keep the rhythm. A studio for lyrics that travel across languages.',
  openGraph: {title: 'LyricStudio — Words in motion', description: 'Lyrics without borders. Translation with soul.', type: 'website'},
  twitter: {card: 'summary_large_image'},
};

export default function Layout({children}: {children: React.ReactNode}) {
  return <html lang="en" className={`${display.variable} ${serif.variable} ${mono.variable}`}>
    <body>
      <SiteHeader/>
      {children}
      <footer>LyricStudio <span>Made for the way music makes you feel.</span></footer>
    </body>
  </html>;
}
