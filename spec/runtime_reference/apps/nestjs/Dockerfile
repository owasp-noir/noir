FROM node:22.16.0-slim
WORKDIR /app
COPY package*.json ./
RUN npm ci --ignore-scripts
COPY tsconfig.json dump.ts ./
COPY src ./src
RUN npx --no-install tsc
ENTRYPOINT ["node", "dist/dump.js"]
