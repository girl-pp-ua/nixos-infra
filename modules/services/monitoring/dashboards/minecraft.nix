# jobs from the minecraft-servers modules (minecraft-status, minecraft-jvm, minecraft-game) and node exporter (systemd)
{ pkgs, lib, ... }:
let
  ds = {
    type = "prometheus";
    uid = "victoriametrics";
  };
  sel = ''instance="$instance"'';
  # telemetry when present, else the JMX series (minecraft-jvm)
  tick = "(${
    lib.concatMapStringsSep " or "
      (job: ''max without (job) (minecraft_tick_time_milliseconds{${sel},job="${job}"})'')
      [
        "minecraft-game"
        "minecraft-jvm"
      ]
  })";
  logsDs = {
    type = "victoriametrics-logs-datasource";
    uid = "victorialogs";
  };
  logsSel = ''server:~".+" server:$server'';
  status = metric: "max without (server_version) (${metric}{${sel}})";
  unitState =
    state: ''max(node_systemd_unit_state{${sel},name=~"minecraft-server-.*\\.service",state${state}})'';
  healthy = "max(minecraft_status_healthy{${sel}})";
  serverStatus = lib.concatStringsSep " or " [
    "(${unitState ''="deactivating"''} == 1)"
    "((${unitState ''="active"''} == 1 and ${healthy} == 1) * 3)"
    "((${unitState ''=~"activating|active"''} == 1) * 2)"
    "((${unitState ''=~"inactive|failed"''} == 1) * 0)"
    "(${healthy} * 3)"
  ];
  chatFilter = ''${logsSel} logger:"net.minecraft.server.MinecraftServer" _msg:~"^(\\[Not Secure\\] )?<[^>]+> "'';
  logs = y: x: w: h: title: expr: {
    type = "logs";
    inherit title;
    datasource = logsDs;
    gridPos = {
      inherit
        x
        y
        w
        h
        ;
    };
    targets = [
      {
        refId = "A";
        editorMode = "code";
        queryType = "instant";
        inherit expr;
        maxLines = 1000;
      }
    ];
    options = {
      showTime = true;
      wrapLogMessage = true;
      sortOrder = "Ascending";
      enableInfiniteScrolling = true;
      enableLogDetails = true;
      dedupStrategy = "none";
    };
  };
  logsVar = name: query: {
    inherit name;
    label = name;
    type = "query";
    datasource = logsDs;
    query = {
      refId = name;
      type = "fieldValue";
      field = name;
      inherit query;
      limit = 1000;
    };
    multi = true;
    includeAll = true;
    allValue = "*";
    current = {
      text = [ "All" ];
      value = [ "$__all" ];
    };
    refresh = 2;
    sort = 1;
  };
  target = expr: legendFormat: {
    refId = legendFormat;
    inherit expr legendFormat;
  };
  panel = type: title: gridPos: unit: targets: {
    inherit
      type
      title
      gridPos
      targets
      ;
    datasource = ds;
    fieldConfig.defaults.unit = unit;
  };
  statAt =
    x: y: w: title: unit: expr:
    panel "stat" title {
      inherit x y w;
      h = 4;
    } unit [ (target expr title) ]
    // {
      options.reduceOptions.calcs = [ "lastNotNull" ];
    };
  stat =
    x: title: unit: expr:
    panel "stat" title {
      inherit x;
      y = 0;
      w = 4;
      h = 4;
    } unit [ (target expr title) ]
    // {
      options.reduceOptions.calcs = [ "lastNotNull" ];
    };
  graph =
    x: y: title: unit: targets:
    panel "timeseries" title {
      inherit x y;
      w = 12;
      h = 8;
    } unit targets;
  row = y: title: {
    type = "row";
    inherit title;
    collapsed = false;
    gridPos = {
      x = 0;
      inherit y;
      w = 24;
      h = 1;
    };
    panels = [ ];
  };
  # current value per label, biggest first
  bars =
    x: y: title: legend: expr:
    panel "bargauge" title {
      inherit x y;
      w = 12;
      h = 10;
    } "none" [ ((target expr legend) // { instant = true; }) ]
    // {
      options = {
        orientation = "horizontal";
        displayMode = "basic";
        showUnfilled = true;
        reduceOptions.calcs = [ "lastNotNull" ];
      };
      fieldConfig.defaults = {
        unit = "none";
        color.mode = "continuous-GrYlRd";
      };
      transformations = [
        {
          id = "sortBy";
          options.sort = [
            {
              field = "Value";
              desc = true;
            }
          ];
        }
      ];
    };
  # drops the "minecraft:" namespace from dimension ids in legends
  dims = expr: ''label_replace(${expr}, "dimension", "$1", "dimension", "minecraft:(.*)")'';
  limit50 = {
    thresholds = {
      mode = "absolute";
      steps = [
        {
          color = "green";
          value = null;
        }
        {
          color = "red";
          value = 50;
        }
      ];
    };
    custom.thresholdsStyle.mode = "line";
  };
in
pkgs.writeText "minecraft.json" (
  builtins.toJSON {
    uid = "minecraft";
    title = "Minecraft";
    tags = [ "minecraft" ];
    schemaVersion = 39;
    refresh = "1m";
    time = {
      from = "now-24h";
      to = "now";
    };
    templating.list = [
      {
        name = "instance";
        type = "query";
        datasource = ds;
        query = "label_values(minecraft_status_healthy, instance)";
        refresh = 1;
      }
      (logsVar "server" "*")
      (logsVar "level" "server:$server")
      {
        name = "search";
        label = "search";
        type = "textbox";
        query = "";
        current = {
          text = "";
          value = "";
        };
      }
    ];
    panels = [
      (
        stat 0 "Status" "none" serverStatus
        // {
          fieldConfig.defaults = {
            mappings = [
              {
                type = "value";
                options = {
                  "0" = {
                    text = "down";
                    color = "red";
                  };
                  "1" = {
                    text = "stopping";
                    color = "orange";
                  };
                  "2" = {
                    text = "starting";
                    color = "yellow";
                  };
                  "3" = {
                    text = "up";
                    color = "green";
                  };
                };
              }
            ];
            color.mode = "thresholds";
          };
        }
      )
      (stat 4 "Players" "none" (status "minecraft_status_players_online_count"))
      (stat 8 "MSPT" "ms" tick)
      (
        stat 12 "TPS" "none" "clamp_max(1000 / ${tick}, 20)"
        // {
          # fixed scale: a steady 20 otherwise draws along the bottom of the sparkline
          fieldConfig.defaults = {
            unit = "none";
            min = 0;
            max = 20;
            decimals = 1;
          };
        }
      )
      (stat 16 "Heap used" "bytes" ''jvm_memory_used_bytes{${sel},job="minecraft-jvm",area="heap"}'')
      (stat 20 "Ping" "s" (status "minecraft_status_response_time_seconds"))

      (logs 4 0 24 14 "Server log" "${logsSel} level:$level $search")
      (logs 18 0 12 10 "Chat" chatFilter)
      (logs 18 12 12 10 "Joins and leaves" ''${logsSel} _msg:~"(joined|left) the game$"'')

      (row 28 "Tick")
      (statAt 0 29 12 "Longest tick" "ms" "minecraft_tick_time_max_milliseconds{${sel}}")
      (
        statAt 12 29 12 "Since last tick" "s" "minecraft_last_tick_age_seconds{${sel}}"
        // {
          fieldConfig.defaults = {
            unit = "s";
            color.mode = "thresholds";
            thresholds = {
              mode = "absolute";
              steps = [
                {
                  color = "green";
                  value = null;
                }
                {
                  color = "orange";
                  value = 2;
                }
                {
                  color = "red";
                  value = 30;
                }
              ];
            };
          };
        }
      )
      (
        graph 0 33 "Tick time" "ms" [
          (target tick "average")
          (target "minecraft_tick_time_max_milliseconds{${sel}}" "longest")
        ]
        // {
          fieldConfig.defaults = lib.recursiveUpdate limit50 {
            unit = "ms";
          };
        }
      )
      (
        graph 12 33 "Tick time by dimension" "ms" [
          (target (dims "minecraft_dimension_tick_milliseconds{${sel}} > 0.05") "{{dimension}}")
        ]
        // {
          fieldConfig.defaults = lib.recursiveUpdate limit50 {
            unit = "ms";
            custom.stacking.mode = "normal";
            custom.fillOpacity = 40;
          };
        }
      )
      (graph 0 41 "Server thread queue" "none" [
        (target "minecraft_server_tasks_pending{${sel}}" "server tasks")
        (target "sum(minecraft_chunk_tasks_pending{${sel}})" "chunk tasks")
      ])
      (graph 12 41 "Scheduled ticks" "none" [
        (target "sum(minecraft_scheduled_block_ticks{${sel}})" "block")
        (target "sum(minecraft_scheduled_fluid_ticks{${sel}})" "fluid")
      ])

      (row 49 "World")
      (graph 0 50 "Loaded chunks" "none" [
        (target (dims "minecraft_chunks_loaded{${sel}}") "{{dimension}}")
        (target "sum(minecraft_chunks_entity_ticking{${sel}})" "entity-ticking, all")
        (target "sum(minecraft_chunks_forced{${sel}})" "forced, all")
      ])
      (graph 12 50 "Chunks loaded and generated" "none" [
        (target "sum(rate(minecraft_chunks_loaded_total{${sel}}[5m])) * 60" "loaded per minute")
        (target "sum(rate(minecraft_chunks_generated_total{${sel}}[5m])) * 60" "generated per minute")
      ])
      (graph 0 58 "Entities by dimension" "none" [
        (target (dims "sum by (dimension) (minecraft_entities{${sel}})") "{{dimension}}")
      ])
      (graph 12 58 "Ticking block entities by dimension" "none" [
        (target (dims "sum by (dimension) (minecraft_block_entities_ticking{${sel}})") "{{dimension}}")
      ])
      (bars 0 66 "Most common entities (now)" "{{type}}"
        "topk(15, sum by (type) (minecraft_entities{${sel}}))"
      )
      (bars 12 66 "Most common ticking block entities (now)" "{{type}}"
        "topk(15, sum by (type) (minecraft_block_entities_ticking{${sel}}))"
      )

      (row 76 "Ships and trains")
      (graph 0 77 "Sable ships" "none" [
        (target "sum(sable_sub_levels{${sel}})" "loaded")
        (target "sum(sable_sub_levels_moving{${sel}})" "moving")
      ])
      (graph 12 77 "Create trains" "none" [
        (target "create_trains{${sel}}" "trains")
        (target "create_trains_moving{${sel}}" "moving")
        (target "create_trains_derailed{${sel}}" "derailed")
      ])

      (row 85 "Players and network")
      (graph 0 86 "Players online" "none" [
        (target (status "minecraft_status_players_online_count") "online")
      ])
      (graph 12 86 "Player ping" "ms" [
        (target "minecraft_player_ping_milliseconds{${sel}}" "{{player}}")
      ])
      (graph 0 94 "Packets per tick" "none" [
        (target "minecraft_packets_sent_per_tick{${sel}}" "sent")
        (target "minecraft_packets_received_per_tick{${sel}}" "received")
      ])
      (graph 12 94 "Players by dimension" "none" [
        (target (dims "minecraft_players{${sel}} > 0") "{{dimension}}")
      ])

      (row 102 "JVM")
      (graph 0 103 "Heap" "bytes" [
        (target ''jvm_memory_used_bytes{${sel},job="minecraft-jvm",area="heap"}'' "used")
        (target ''jvm_memory_committed_bytes{${sel},job="minecraft-jvm",area="heap"}'' "committed")
        (target ''jvm_memory_max_bytes{${sel},job="minecraft-jvm",area="heap"}'' "max")
      ])
      (graph 12 103 "GC time" "percentunit" [
        (target ''rate(jvm_gc_collection_seconds_sum{${sel},job="minecraft-jvm"}[5m])'' "{{gc}}")
      ])
      (graph 0 111 "CPU" "none" [
        (target ''rate(process_cpu_seconds_total{${sel},job="minecraft-jvm"}[5m])'' "cores")
      ])
      (graph 12 111 "Threads" "none" [
        (target ''jvm_threads_current{${sel},job="minecraft-jvm"}'' "threads")
      ])

      {
        type = "timeseries";
        title = "Log volume by level";
        datasource = logsDs;
        gridPos = {
          x = 0;
          y = 119;
          w = 24;
          h = 6;
        };
        targets = [
          {
            refId = "A";
            editorMode = "code";
            queryType = "statsRange";
            expr = "${logsSel} | stats by (level) count() hits";
            legendFormat = "{{level}}";
          }
        ];
        fieldConfig.defaults.custom = {
          drawStyle = "bars";
          fillOpacity = 80;
          stacking.mode = "normal";
        };
      }
    ];
  }
)
