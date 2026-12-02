import type {NextConfig} from 'next';

const nextConfig: NextConfig = {
  async headers() {
    return [{
      source: '/:catalog(albums|artists)/:id(\\d+)',
      // Next's navigation payloads have their own request-dependent variants.
      missing: [
        {type: 'header', key: 'rsc'},
        {type: 'header', key: 'next-action'},
        {type: 'query', key: '_rsc'},
      ],
      headers: [
        {key: 'Cache-Control', value: 'public, max-age=0, must-revalidate'},
        {key: 'Vercel-CDN-Cache-Control', value: 'public, s-maxage=300, stale-while-revalidate=60'},
      ],
    }];
  },
};

export default nextConfig;
