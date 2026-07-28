(function () {
  "use strict";

  var POLL_INTERVAL = 5000;
  var REQUEST_TIMEOUT = 4000;

  function formatNumber(value) {
    return new Intl.NumberFormat().format(Number(value) || 0);
  }

  function setText(selector, value) {
    var element = document.querySelector(selector);
    if (element) element.textContent = value;
  }

  function boot() {
    var canvas = document.querySelector("[data-working-bro-metrics]");
    if (!canvas) return;

    var status = document.querySelector("[data-metrics-status]");
    if (typeof window.Chart !== "function") {
      if (status) {
        status.textContent = "Chart.js could not be loaded.";
        status.dataset.state = "error";
      }
      return;
    }

    var chart = new window.Chart(canvas.getContext("2d"), {
      type: "line",
      data: {
        labels: [],
        datasets: [
          {
            label: "Enqueued",
            data: [],
            borderColor: "#7c6dfa",
            backgroundColor: "rgba(124, 109, 250, .12)",
            borderWidth: 2,
            pointRadius: 0,
            pointHitRadius: 10,
            tension: 0.22
          },
          {
            label: "Succeeded",
            data: [],
            borderColor: "#2ecc7a",
            backgroundColor: "rgba(46, 204, 122, .1)",
            borderWidth: 2,
            fill: true,
            pointRadius: 0,
            pointHitRadius: 10,
            tension: 0.22
          },
          {
            label: "Failed attempts",
            data: [],
            borderColor: "#f04f54",
            backgroundColor: "rgba(240, 79, 84, .08)",
            borderWidth: 1.6,
            pointRadius: 0,
            pointHitRadius: 10,
            tension: 0.22
          }
        ]
      },
      options: {
        responsive: true,
        maintainAspectRatio: false,
        animation: false,
        normalized: true,
        interaction: {
          intersect: false,
          mode: "index"
        },
        plugins: {
          legend: {
            display: false
          },
          tooltip: {
            backgroundColor: "#171c31",
            borderColor: "rgba(255, 255, 255, .1)",
            borderWidth: 1,
            titleColor: "#dde4f5",
            bodyColor: "#aeb8d3",
            padding: 10
          }
        },
        scales: {
          x: {
            grid: {
              display: false
            },
            ticks: {
              color: "#65739a",
              maxTicksLimit: 5,
              maxRotation: 0
            },
            border: {
              color: "rgba(255, 255, 255, .065)"
            }
          },
          y: {
            beginAtZero: true,
            grid: {
              color: "rgba(60, 72, 108, .42)"
            },
            ticks: {
              color: "#65739a",
              precision: 0
            },
            border: {
              display: false
            }
          }
        }
      }
    });

    var inFlight = false;

    function update(payload) {
      chart.data.labels = payload.labels;
      chart.data.datasets[0].data = payload.series.enqueued;
      chart.data.datasets[1].data = payload.series.success;
      chart.data.datasets[2].data = payload.series.failure;
      chart.update("none");

      setText("[data-metric-total='enqueued']", formatNumber(payload.totals.enqueued));
      setText("[data-metric-total='success']", formatNumber(payload.totals.success));
      setText("[data-metric-total='failure']", formatNumber(payload.totals.failure));
      setText("[data-metric-total='success-rate']", payload.totals.success_rate);

      if (status) {
        var updatedAt = new Date(payload.generated_at);
        status.textContent = "Updated " + updatedAt.toLocaleTimeString([], {
          hour: "2-digit",
          minute: "2-digit",
          second: "2-digit"
        });
        status.dataset.state = "ready";
      }
    }

    function refresh() {
      if (inFlight || document.hidden) return;
      inFlight = true;
      var controller = new AbortController();
      var timeout = window.setTimeout(function () {
        controller.abort();
      }, REQUEST_TIMEOUT);

      window.fetch(canvas.dataset.metricsUrl, {
        headers: { Accept: "application/json" },
        cache: "no-store",
        signal: controller.signal
      }).then(function (response) {
        if (!response.ok) throw new Error("HTTP " + response.status);
        return response.json();
      }).then(update).catch(function () {
        if (status) {
          status.textContent = "Metrics update failed. Retrying…";
          status.dataset.state = "error";
        }
      }).finally(function () {
        window.clearTimeout(timeout);
        inFlight = false;
      });
    }

    refresh();
    var poller = window.setInterval(refresh, POLL_INTERVAL);
    document.addEventListener("visibilitychange", function () {
      if (!document.hidden) refresh();
    });
    window.addEventListener("pagehide", function () {
      window.clearInterval(poller);
    }, { once: true });
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", boot, { once: true });
  } else {
    boot();
  }
}());
