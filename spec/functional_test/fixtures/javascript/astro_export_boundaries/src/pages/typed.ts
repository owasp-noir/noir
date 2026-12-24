const example = 'export const GET = ignored';
// 앞의 문자열과 주석은 핸들러의 줄 위치를 바꾸지 않는다.
export async function GET(): Promise<Response> { return new Response(example); }
