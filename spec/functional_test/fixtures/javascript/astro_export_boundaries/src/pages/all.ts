export const ALL = () => respond();
function respond() { return new Response('any method'); }
export const GET = () => readResponse();
function readResponse() { return new Response('explicit GET'); }
