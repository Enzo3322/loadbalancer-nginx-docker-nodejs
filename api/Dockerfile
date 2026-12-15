FROM node:22-alpine

ENV NODE_ENV=production

WORKDIR /app

COPY --chown=node:node . .

USER node

EXPOSE 9000

CMD ["node", "server.js"]