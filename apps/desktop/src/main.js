import "../../../assets/design/tokens.css";
import "./app.css";
import { mount } from "svelte";
import App from "./App.svelte";
import { setupTitlebarDragRegions } from "./titlebar.js";

const app = mount(App, { target: document.getElementById("app") });

setupTitlebarDragRegions();

export default app;
