export default function Post({ id }) { return <div>{id}</div> }
export async function getServerSideProps({ params }) { return { props: { id: params.id } } }
