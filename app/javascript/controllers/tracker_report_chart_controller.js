import { Controller } from "@hotwired/stimulus"

const COLORS = ["#6b21a8", "#0f766e", "#b45309", "#1d4ed8", "#be185d", "#4d7c0f"]

export default class extends Controller {
  static targets = ["canvas", "display", "fallback", "fallbackGroup", "filter"]
  static values = { type: String, data: Object }

  connect() {
    this.render()
    if (!window.Chart) {
      this.loadHandler = () => this.render()
      window.addEventListener("load", this.loadHandler, { once: true })
    }
  }

  disconnect() {
    this.chart?.destroy()
    this.chart = null
    if (this.loadHandler) window.removeEventListener("load", this.loadHandler)
  }

  render() {
    const selected = this.hasFilterTarget ? this.filterTarget.value : Object.keys(this.dataValue)[0]
    const data = this.dataValue[selected]
    if (!data) return

    for (const group of this.fallbackGroupTargets) {
      group.hidden = group.dataset.breakdown !== selected
    }
    this.chart?.destroy()
    this.chart = null
    this.displayTarget.hidden = true
    this.fallbackTarget.classList.remove("sr-only")
    if (!window.Chart) return

    const line = this.typeValue === "line_chart"
    const horizontal = this.typeValue === "bar_chart"
    this.displayTarget.hidden = false
    try {
      this.chart = new window.Chart(this.canvasTarget, {
        type: line ? "line" : "bar",
        data: {
          labels: data.labels,
          datasets: data.datasets.map((dataset, index) => ({
            ...dataset,
            backgroundColor: COLORS[index % COLORS.length],
            borderColor: COLORS[index % COLORS.length],
            borderWidth: line ? 2 : 0,
            tension: 0.15
          }))
        },
        options: {
          responsive: true, maintainAspectRatio: false, animation: false,
          indexAxis: horizontal ? "y" : "x",
          plugins: { legend: { display: data.datasets.length > 1, position: "bottom" } },
          scales: {
            [horizontal ? "x" : "y"]: { beginAtZero: !line },
            [horizontal ? "y" : "x"]: { ticks: { autoSkip: !horizontal } }
          }
        }
      })
      this.fallbackTarget.classList.add("sr-only")
    } catch {
      this.displayTarget.hidden = true
    }
  }
}
