import { createApp } from "vue";
import App from "./App.vue";
import router from "./router";
import { auth } from "./store/auth";
import "./style.css";

auth.renew();
createApp(App).use(router).mount("#app");
