import express from 'express';
import { ApolloServer } from '@apollo/server';
import { expressMiddleware } from '@apollo/server/express4';

const typeDefs = `#graphql
  type Query {
    status: String
  }
`;

const server = new ApolloServer({ typeDefs });
const graphqlApp = express();
graphqlApp.use('/custom-graphql', expressMiddleware(server));
