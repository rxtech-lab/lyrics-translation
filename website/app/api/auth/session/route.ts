import {identity} from '@/lib/auth';

export async function GET() {
  const signedIn = await identity().then(Boolean, () => false);
  return Response.json({signedIn}, {headers: {'Cache-Control': 'private, no-store'}});
}
