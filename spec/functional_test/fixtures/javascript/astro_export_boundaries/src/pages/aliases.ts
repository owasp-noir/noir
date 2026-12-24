const GET = () => new Response('helper');
const write = () => new Response('saved');
export { GET as helper, write as POST };
