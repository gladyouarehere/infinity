   (list :id "os-inventory" :name "AgentBench OS · Inventory Adaptation" :category "agent" :uses-agents t
         :badge "Local workspace · 5 tasks"
         :description "Five AgentBench OS Interaction inventory questions adapted to a local fixture. Not an official AgentBench score."
         :defaults (lambda () (jobj "trials" 1)))
   (list :id "filesystem" :name "Filesystem Operations" :category "agent" :uses-agents t
         :badge "Local workspace · Agent"
         :description "Organize and reconcile files. Graded on contents, preservation and removal, not which tools the agent uses."
         :defaults (lambda () (jobj "trials" 1)))
   (list :id "office" :name "Office Workflows" :category "agent" :uses-agents t
         :badge "Local workspace · Agent"
         :description "Complete document and office-data workflows in a disposable workspace. Graded on the resulting files, not GUI or shell actions."
         :defaults (lambda () (jobj "trials" 1)))