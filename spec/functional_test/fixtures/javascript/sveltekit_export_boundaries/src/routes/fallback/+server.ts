export const POST = () => new Response('saved');
export const fallback = () => respond();
function respond() { return new Response('all other methods'); }
