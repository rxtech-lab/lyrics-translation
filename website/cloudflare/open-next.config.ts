import {defineCloudflareConfig} from '@opennextjs/cloudflare';

export default {
  ...defineCloudflareConfig(),
  // Run Next directly so the adapter doesn't re-enter the preview build.
  buildCommand: 'bunx next build',
};
