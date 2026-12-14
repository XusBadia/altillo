import { defineConfig } from "vite";
import { fileURLToPath } from "node:url";

export default defineConfig({
  build: {
    rolldownOptions: {
      input: {
        en: fileURLToPath(new URL("./index.html", import.meta.url)),
        es: fileURLToPath(new URL("./es/index.html", import.meta.url)),
        privacy: fileURLToPath(new URL("./privacy/index.html", import.meta.url)),
        privacidad: fileURLToPath(new URL("./es/privacidad/index.html", import.meta.url)),
        ca: fileURLToPath(new URL("./ca/index.html", import.meta.url)),
        privadesa: fileURLToPath(new URL("./ca/privadesa/index.html", import.meta.url)),
        notchnook: fileURLToPath(new URL("./notchnook-alternative/index.html", import.meta.url)),
        notchnookEs: fileURLToPath(new URL("./es/alternativa-notchnook/index.html", import.meta.url)),
        features: fileURLToPath(new URL("./features/index.html", import.meta.url)),
        featureAgents: fileURLToPath(new URL("./features/agents/index.html", import.meta.url)),
        featureAiUsage: fileURLToPath(new URL("./features/ai-usage/index.html", import.meta.url)),
        featureShelf: fileURLToPath(new URL("./features/shelf/index.html", import.meta.url)),
        featureDrawer: fileURLToPath(new URL("./features/drawer/index.html", import.meta.url)),
        featureHome: fileURLToPath(new URL("./features/home/index.html", import.meta.url)),
        featureMail: fileURLToPath(new URL("./features/mail/index.html", import.meta.url)),
      },
    },
  },
});
