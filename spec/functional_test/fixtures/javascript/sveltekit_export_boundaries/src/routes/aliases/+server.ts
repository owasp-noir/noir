const read = () => new Response('read');
const POST = () => new Response('helper');
export { read as GET, POST as helper };
