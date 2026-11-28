resource "google_monitoring_dashboard" "llm_d_cpu_dashboard" {
  project = var.project_id
  dashboard_json = jsonencode({
    displayName = "llm-d CPU Inference Lab (${var.cluster_name})"
    gridLayout = {
      columns = "2"
      widgets = [
        {
          title = "Pod CPU Usage (Cores) in ${var.namespace}"
          xyChart = {
            dataSets = [{
              timeSeriesQuery = {
                timeSeriesFilter = {
                  filter = "metric.type=\"kubernetes.io/container/cpu/core_usage_time\" resource.type=\"k8s_container\" resource.label.\"cluster_name\"=\"${var.cluster_name}\" resource.label.\"namespace_name\"=\"${var.namespace}\""
                  aggregation = {
                    alignmentPeriod    = "60s"
                    perSeriesAligner   = "ALIGN_RATE"
                    crossSeriesReducer = "REDUCE_SUM"
                    groupByFields      = ["resource.label.\"pod_name\""]
                  }
                }
              }
              plotType = "LINE"
            }]
          }
        },
        {
          title = "Pod Memory Usage (Bytes) in ${var.namespace}"
          xyChart = {
            dataSets = [{
              timeSeriesQuery = {
                timeSeriesFilter = {
                  filter = "metric.type=\"kubernetes.io/container/memory/used_bytes\" resource.type=\"k8s_container\" resource.label.\"cluster_name\"=\"${var.cluster_name}\" resource.label.\"namespace_name\"=\"${var.namespace}\""
                  aggregation = {
                    alignmentPeriod    = "60s"
                    perSeriesAligner   = "ALIGN_MEAN"
                    crossSeriesReducer = "REDUCE_SUM"
                    groupByFields      = ["resource.label.\"pod_name\""]
                  }
                }
              }
              plotType = "LINE"
            }]
          }
        },
        {
          title = "Container Restart Counts in ${var.namespace}"
          xyChart = {
            dataSets = [{
              timeSeriesQuery = {
                timeSeriesFilter = {
                  filter = "metric.type=\"kubernetes.io/container/restart_count\" resource.type=\"k8s_container\" resource.label.\"cluster_name\"=\"${var.cluster_name}\" resource.label.\"namespace_name\"=\"${var.namespace}\""
                  aggregation = {
                    alignmentPeriod    = "60s"
                    perSeriesAligner   = "ALIGN_MAX"
                    crossSeriesReducer = "REDUCE_MAX"
                    groupByFields      = ["resource.label.\"pod_name\"", "resource.label.\"container_name\""]
                  }
                }
              }
              plotType = "LINE"
            }]
          }
        },
        {
          title = "llm-d EPP Ready Endpoints & Active KV Subscribers"
          xyChart = {
            dataSets = [
              {
                timeSeriesQuery = {
                  timeSeriesFilter = {
                    filter = "metric.type=\"prometheus.googleapis.com/llm_d_epp_ready_endpoints/gauge\" resource.type=\"prometheus_target\" resource.label.\"cluster\"=\"${var.cluster_name}\" resource.label.\"namespace\"=\"${var.namespace}\""
                    aggregation = {
                      alignmentPeriod  = "60s"
                      perSeriesAligner = "ALIGN_MEAN"
                    }
                  }
                }
                plotType = "LINE"
              },
              {
                timeSeriesQuery = {
                  timeSeriesFilter = {
                    filter = "metric.type=\"prometheus.googleapis.com/llm_d_epp_kv_cache_events_active_subscribers/gauge\" resource.type=\"prometheus_target\" resource.label.\"cluster\"=\"${var.cluster_name}\" resource.label.\"namespace\"=\"${var.namespace}\""
                    aggregation = {
                      alignmentPeriod  = "60s"
                      perSeriesAligner = "ALIGN_MEAN"
                    }
                  }
                }
                plotType = "LINE"
              }
            ]
          }
        },
        {
          title = "llm-d EPP Request Rate vs Error Rate (req/s)"
          xyChart = {
            dataSets = [
              {
                timeSeriesQuery = {
                  timeSeriesFilter = {
                    filter = "metric.type=\"prometheus.googleapis.com/llm_d_epp_request_total/counter\" resource.type=\"prometheus_target\" resource.label.\"cluster\"=\"${var.cluster_name}\" resource.label.\"namespace\"=\"${var.namespace}\""
                    aggregation = {
                      alignmentPeriod    = "60s"
                      perSeriesAligner   = "ALIGN_RATE"
                      crossSeriesReducer = "REDUCE_SUM"
                      groupByFields      = ["metric.label.\"target_model_name\""]
                    }
                  }
                }
                plotType = "LINE"
              },
              {
                timeSeriesQuery = {
                  timeSeriesFilter = {
                    filter = "metric.type=\"prometheus.googleapis.com/llm_d_epp_request_error_total/counter\" resource.type=\"prometheus_target\" resource.label.\"cluster\"=\"${var.cluster_name}\" resource.label.\"namespace\"=\"${var.namespace}\""
                    aggregation = {
                      alignmentPeriod    = "60s"
                      perSeriesAligner   = "ALIGN_RATE"
                      crossSeriesReducer = "REDUCE_SUM"
                      groupByFields      = ["metric.label.\"error_code\""]
                    }
                  }
                }
                plotType = "LINE"
              }
            ]
          }
        },
        {
          title = "vLLM Time To First Token (TTFT p95, seconds)"
          xyChart = {
            dataSets = [{
              timeSeriesQuery = {
                timeSeriesFilter = {
                  filter = "metric.type=\"prometheus.googleapis.com/vllm:time_to_first_token_seconds/histogram\" resource.type=\"prometheus_target\" resource.label.\"cluster\"=\"${var.cluster_name}\" resource.label.\"namespace\"=\"${var.namespace}\""
                  aggregation = {
                    alignmentPeriod    = "60s"
                    perSeriesAligner   = "ALIGN_DELTA"
                    crossSeriesReducer = "REDUCE_PERCENTILE_95"
                    groupByFields      = ["resource.label.\"pod\""]
                  }
                }
              }
              plotType = "LINE"
            }]
          }
        },
        {
          title = "vLLM Generation Token Throughput (tokens/s per Pod)"
          xyChart = {
            dataSets = [{
              timeSeriesQuery = {
                timeSeriesFilter = {
                  filter = "metric.type=\"prometheus.googleapis.com/vllm:generation_tokens_total/counter\" resource.type=\"prometheus_target\" resource.label.\"cluster\"=\"${var.cluster_name}\" resource.label.\"namespace\"=\"${var.namespace}\""
                  aggregation = {
                    alignmentPeriod    = "60s"
                    perSeriesAligner   = "ALIGN_RATE"
                    crossSeriesReducer = "REDUCE_SUM"
                    groupByFields      = ["resource.label.\"pod\""]
                  }
                }
              }
              plotType = "LINE"
            }]
          }
        },
        {
          title = "vLLM Prefix Cache Queries vs Hits Rate (tokens/s per Pod)"
          xyChart = {
            dataSets = [
              {
                timeSeriesQuery = {
                  timeSeriesFilter = {
                    filter = "metric.type=\"prometheus.googleapis.com/vllm:prefix_cache_queries_total/counter\" resource.type=\"prometheus_target\" resource.label.\"cluster\"=\"${var.cluster_name}\" resource.label.\"namespace\"=\"${var.namespace}\""
                    aggregation = {
                      alignmentPeriod    = "60s"
                      perSeriesAligner   = "ALIGN_RATE"
                      crossSeriesReducer = "REDUCE_SUM"
                      groupByFields      = ["resource.label.\"pod\""]
                    }
                  }
                }
                plotType = "LINE"
              },
              {
                timeSeriesQuery = {
                  timeSeriesFilter = {
                    filter = "metric.type=\"prometheus.googleapis.com/vllm:prefix_cache_hits_total/counter\" resource.type=\"prometheus_target\" resource.label.\"cluster\"=\"${var.cluster_name}\" resource.label.\"namespace\"=\"${var.namespace}\""
                    aggregation = {
                      alignmentPeriod    = "60s"
                      perSeriesAligner   = "ALIGN_RATE"
                      crossSeriesReducer = "REDUCE_SUM"
                      groupByFields      = ["resource.label.\"pod\""]
                    }
                  }
                }
                plotType = "LINE"
              }
            ]
          }
        },
        {
          title = "vLLM Active Running vs Waiting Queue Depth per Pod"
          xyChart = {
            dataSets = [
              {
                timeSeriesQuery = {
                  timeSeriesFilter = {
                    filter = "metric.type=\"prometheus.googleapis.com/vllm:num_requests_running/gauge\" resource.type=\"prometheus_target\" resource.label.\"cluster\"=\"${var.cluster_name}\" resource.label.\"namespace\"=\"${var.namespace}\""
                    aggregation = {
                      alignmentPeriod    = "60s"
                      perSeriesAligner   = "ALIGN_MEAN"
                      crossSeriesReducer = "REDUCE_SUM"
                      groupByFields      = ["resource.label.\"pod\""]
                    }
                  }
                }
                plotType = "LINE"
              },
              {
                timeSeriesQuery = {
                  timeSeriesFilter = {
                    filter = "metric.type=\"prometheus.googleapis.com/vllm:num_requests_waiting/gauge\" resource.type=\"prometheus_target\" resource.label.\"cluster\"=\"${var.cluster_name}\" resource.label.\"namespace\"=\"${var.namespace}\""
                    aggregation = {
                      alignmentPeriod    = "60s"
                      perSeriesAligner   = "ALIGN_MEAN"
                      crossSeriesReducer = "REDUCE_SUM"
                      groupByFields      = ["resource.label.\"pod\""]
                    }
                  }
                }
                plotType = "LINE"
              }
            ]
          }
        },
        {
          title = "llm-d Flow Control Queue Size & Pool Saturation"
          xyChart = {
            dataSets = [
              {
                timeSeriesQuery = {
                  timeSeriesFilter = {
                    filter = "metric.type=\"prometheus.googleapis.com/llm_d_epp_flow_control_queue_size/gauge\" resource.type=\"prometheus_target\" resource.label.\"cluster\"=\"${var.cluster_name}\" resource.label.\"namespace\"=\"${var.namespace}\""
                    aggregation = {
                      alignmentPeriod    = "60s"
                      perSeriesAligner   = "ALIGN_MAX"
                      crossSeriesReducer = "REDUCE_SUM"
                      groupByFields      = ["metric.label.\"priority\""]
                    }
                  }
                }
                plotType = "LINE"
              },
              {
                timeSeriesQuery = {
                  timeSeriesFilter = {
                    filter = "metric.type=\"prometheus.googleapis.com/llm_d_epp_flow_control_pool_saturation/gauge\" resource.type=\"prometheus_target\" resource.label.\"cluster\"=\"${var.cluster_name}\" resource.label.\"namespace\"=\"${var.namespace}\""
                    aggregation = {
                      alignmentPeriod    = "60s"
                      perSeriesAligner   = "ALIGN_MEAN"
                      crossSeriesReducer = "REDUCE_MAX"
                      groupByFields      = ["metric.label.\"stage\""]
                    }
                  }
                }
                plotType = "LINE"
              }
            ]
          }
        }
      ]
    }
  })

  depends_on = [google_project_service.apis]
}
