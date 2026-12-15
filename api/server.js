import { createServer } from "node:http";

const PORT = process.env.PORT || 9000;
createServer((req, res) => {
  if (req.url === "/health") {
    res.writeHead(200, { "content-type": "text/plain; charset=utf-8" });
    res.end("ok");
    return;
  }

  res.end(`Hello from replica ${process.env.SERVICE_NAME}`);
}).listen(PORT, () => console.log(`Server running on port ${PORT}`));
