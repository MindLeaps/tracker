import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static targets = ["question", "submit", "loading", "result"]

  useExample(event) {
    if (this.hasSubmitTarget && this.submitTarget.disabled) return
    this.questionTarget.value = event.params.example
    this.questionTarget.focus()
  }

  async startReport(event) {
    event.preventDefault()
    if (this.submitTarget.disabled) {
      return
    }
    const form = event.currentTarget
    const body = new FormData(form)
    this.submitTarget.disabled = true
    this.submitTarget.value = "Generating report…"
    this.resultTarget.hidden = true
    this.loadingTarget.hidden = false
    this.loadingTarget.scrollIntoView({ block: "nearest" })

    try {
      const response = await fetch(form.action, {
        method: "POST",
        body,
        credentials: "same-origin",
        cache: "no-store",
        headers: { "Accept": "text/html", "X-Tracker-Report": "1" }
      })
      const html = await response.text()
      if (!this.element.isConnected) return

      const outcome = new DOMParser().parseFromString(html, "text/html").querySelector("#tracker-chat-result")
      if (response.redirected) {
        this.showError("Your session expired. Sign in to Tracker and try again.")
      } else if (outcome && outcome.childElementCount > 0) {
        this.resultTarget.replaceChildren(...outcome.childNodes)
      } else {
        this.showError("Tracker could not display the report. Please try again.")
      }
    } catch {
      if (this.element.isConnected) this.showError("The report request could not be completed. Please try again.")
    } finally {
      if (this.element.isConnected) {
        this.resetLoading()
        this.resultTarget.focus({ preventScroll: true })
        this.resultTarget.scrollIntoView({ block: "start" })
      }
    }
  }

  showError(message) {
    const alert = document.createElement("div")
    alert.className = "mt-7 rounded-2xl border border-amber-300 bg-amber-50 px-6 py-5 text-base text-amber-950 shadow-sm"
    alert.setAttribute("role", "alert")
    alert.textContent = message
    this.resultTarget.replaceChildren(alert)
  }

  resetLoading() {
    if (!this.hasSubmitTarget) return
    this.submitTarget.disabled = false
    this.submitTarget.value = "Run report"
    this.loadingTarget.hidden = true
    this.resultTarget.hidden = false
  }

}
