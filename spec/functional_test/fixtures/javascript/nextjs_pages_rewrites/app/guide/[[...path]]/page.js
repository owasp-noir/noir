export default async function Page({ params }) { const { path } = await params; return <div>{path ? path.join('/') : 'none'}</div> }
