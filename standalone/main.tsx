import React from "react";
import ReactDOM from "react-dom/client";
import GachaArchive from "../app/components/GachaArchive";
import "../app/globals.css";

const root = document.getElementById("root");

if (!root) throw new Error("找不到應用程式根節點");

ReactDOM.createRoot(root).render(
  <React.StrictMode>
    <GachaArchive />
  </React.StrictMode>,
);
