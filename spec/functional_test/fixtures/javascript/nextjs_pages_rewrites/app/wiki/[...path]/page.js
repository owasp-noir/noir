export default async function Page({ params }) { const { path } = await params; return <div>{path.join('/')}</div> }
