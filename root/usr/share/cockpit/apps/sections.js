"use strict";

// One section per app, with a tile per page inside it. The section heading
// links to the app's home.
// path: where the Cockpit tunnel routes the page on this hostname.
// port: where the app listens on the LAN and tailnet.
const SECTIONS = [
    {
        name: "Grafana", icon: "grafana.svg", path: "/grafana/", port: 3000,
        pages: [
            { name: "EdgeRouter", icon: "edgerouter.svg", path: "/grafana/d/edgerouter" },
            { name: "Backups", icon: "backups.svg", path: "/grafana/d/backups" },
            { name: "Server", icon: "server.svg", path: "/grafana/d/server" },
            { name: "Internet probes", icon: "probes.svg", path: "/grafana/d/probes" },
        ],
    },
];
