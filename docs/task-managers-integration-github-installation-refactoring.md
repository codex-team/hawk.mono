# Проблема с подключением разных репозиториев

Сейчас есть проблема с прикреплением репозиториев к разным проектам и разным воркспейсам: мы храним installationId в проекте, хотя гитхаб выдает его на организацию. 

**Проблема 1. Прикрепление репозитория к другому проекту в том же воркспейсе**

Если пользователь захочет подключить другой репозиторий к еще одному проекту в воркспейсе, он не увидит экран установки приложения (тк оно уже было установлено) — его средиректит на внутреннюю страницу гитхаба с настройками приложения. И мы не получим обращение на Callback URL.

**Проблема 2. Прикрепление репо к проекту в другом воркспейсе**

Пользователь состоит в несольких воркспейсах. Он уже подключал репо к проекту в Ворксейсе "W1". Теперь он хочет подключить другой репо к проекту в воркспейсе "W2" — также не будет вызван Callback URL. 

**Решение**

Пересмотреть хранение `installationId` и user `oauth` data.

## Изменения в хранении и бизнес-логике:

### 1. Храним `installationId` в воркспейсе

```ts
workspace.integrations.github.installations = [
  {
    installationId: number,

    // where app is installed
    account: {
      id: number,
      login: string,
      type: 'User' | 'Organization'
    },

    // who connected it (for audit)
    connectedByHawkUserId: string,
    connectedAt: Date,
    updatedAt: Date,

    // 🔑 delegate for Copilot / agent actions in Worker
    delegatedUser: {
      hawkUserId: string,
      githubUserId: number,
      githubLogin: string,

      status: 'active' | 'missing' | 'revoked',
    }
  }
]
```

Зачем список, а не один объект?

Потому что один workspace может захотеть:
- часть проектов привязать к GitHub org клиента
- часть — к другой org (редко, но бывает)
- часть — из личного профиля


### 2. Изменения в project-level

В коллекции "projects" 

- по-прежнему хранится универсальное поле taskManager
- в "config" мы храним 
  - repoId
  - repoFullName
  - repoLanguage
  - `installationId` — копия installation id, хранящегося в `worksapces` для оптимизации воркера. Воркер сможет работать “по проекту” без дополнительных запросов/джоинов.  


--- 

Тогда при подключении гитхаба в другом проекте воркспейса, мы будем проверять наличие `installationId` у воркспейса и сразу загружать список репозиториев, вместо кнопки Connect GitHub.

--- 

### 3. Хранение GitHub OAuth переезжает в "users"


`project.config.delegatedUser` убираем. 

Будем хранить oauth в пользователе: 

```ts
user.githubAuthorizations = = [
  {
    githubUserId: number,
    githubLogin: string,

    refreshToken: string,
    refreshTokenExpiresAt: Date,

    tokenCreatedAt: Date,
    tokenLastValidatedAt: Date | null,

    status: 'active' | 'revoked'
  }
]
```

- `accessToken` не храним, будем получать его каждый раз, когда нужно сделать действие от имени пользователя (Assign Copilot)
- `refresh` может вернуть новый `refresh_token` → надо обновлять его в user (ротация)

## Обновленные флоу:

A) Нажатие Connect GitHub в проекте P1-1 воркспейса W1 (первое подключение GitHub в W1)
	1.	UI → API: GET `api.hawk.so/integration/github/connect?workspaceId=${workspaceId}`
	2.	API проверяет: есть ли в workspace.integrations.github.installations хотя бы одна installation.
	3.	Если нет:
	  •	API редиректит на GitHub App install URL (/apps/<slug>/installations/new?state=...).
	4.	После установки GitHub возвращает на Setup URL (или ваш обработчик).
	5.	API получает installation_id, запрашивает у GitHub метаданные installation (account login/type/id).
	6.	API сохраняет в workspace.integrations.github.installations[] новую запись.
	7.  Редиректим обратно в гараж
	8.	UI → API: `/integration/github/repositories?workspaceId=${workspaceId}` (список доступных репо через GitHub API).
	9.	Пользователь выбирает repo.
	10.	UI → API: PUT `/integration/github/repository?projectId=${projectId}`
	11.	API сохраняет в projects.P11.taskManager.config:
	      •	repoId / repoFullName / repoLanguage
	      •	installationId (копия)
      и ставит connectedAt/updatedAt.

⸻

B) Нажатие Connect GitHub в проекте P1-2 воркспейса W1 (GitHub уже подключён в W1)

Тут лучше UI текст менять:
	•	если в W1 уже есть installations → показываем Repo Picker (а не “Connect GitHub”).

Flow:
	1.	UI видит: workspace.integrations.github.installations.length > 0
	2.	UI → API: GET repos for chosen installation
	3.	UI открывает repo-picker сразу.
	4.	Пользователь выбирает repo.
	5.	UI → API: PUT `/integration/github/repository?projectId=${projectId}`
	6.	Project P1-2 сохраняет repo binding (и installationId копией).

GitHub install экран не нужен и не появится.

⸻
C) Нажатие Connect GitHub в проекте P2-1 воркспейса W2 (другой воркспейс)

Сценарий 1: у W2 installations ещё нет
	1.	UI → API стартует connect для W2.
	2.	API не находит installations у W2
  3. API проверяет наличие user OAuth (user.githubAuthorizations):
	  -	если OAuth нет → редирект на GitHub OAuth (НЕ install app) → забираем из GitHub API GET /user/installations по user OAuth
	  -	Если oauth есть, забираем из GitHub API GET /user/installations по user OAuth
	4.	Ветвление:
	    •	если installations найдены:
        1.	Пользователь выбирает installation / account (если их несколько).
        2.	API сохраняет installation в workspace.integrations.github.installations (W2).
        3.	Открывается repo-picker → bind repo в P2-1.
    	•	если installations не найдены:
        1.	Пользователь редиректится на GitHub App install page.
        2.	После установки GitHub вызывает Setup URL.
        3.	API получает installationId, сохраняет installation в W2.
        4.	Далее repo-picker → bind repo в P2-1.

	6.	Пользователь выбирает installation/account → API сохраняет installation в W2.
	7.	Далее repo-picker → bind repo в P2-1.

Сценарий 2: у W2 installations уже есть

То же, что и в W1/P12: сразу repo-picker → bind.

⸻

D) Worker: создание Issue (auto)
	1.	Worker выбирает проекты, где:
	•	taskManager.type = github
	•	autoTaskEnabled = true
	•	repo привязан (repoFullName существует)
	2.	Проверяет usage.autoTasksCreated vs MAX_AUTO_TASKS_PER_DAY (UTC dayStart).
	3.	Ищет events по условиям:
	•	taskManagerItem отсутствует
	•	totalCount >= taskThresholdTotalCount
	•	eventDate >= connectedAt (или firstSeen/createdAt)
	4.	Получаетя installation token из workspace проекта 
	5.	Создаёт GitHub Issue через installation token (GitHub App).
	6.	Записывает в event taskManagerItem + createdBy='auto'.
	7.	Атомарно инкрементит project.taskManager.usage.autoTasksCreated.

⸻

E) Worker: назначение Copilot (auto)
    0.  Флоу является продолжением D
	1.	Worker проверяет assignAgent = true
	2.  Поиск делегата - любой юзер из команды, у которого есть user.githubAuthorizations (в будущем может быть опция выбора делегата в настройках)
	3.	Берёт refreshToken из user.githubAuthorizations
	4.	Делает refresh → получает ephemeral access token (в памяти).
	5.	Вызывает GitHub API назначение агента (Copilot) на issue.
	6.	Обновляет event taskManagerItem.assignee = 'copilot' (best-effort).

⸻

F) API: создание issue (manual, кнопка на Event page)
	1.	UI → API: Event.createTaskForEvent(eventId)
	2.	API проверяет:
	•	repo привязан
	•	taskManagerItem отсутствует
	3.  Берет installation token воркспейса
	3.	Создаёт issue через installation token
	4.	Пишет taskManagerItem.createdBy='manual'
	5.	Возвращает ссылку/номер issue.

⸻

G) API: назначение Copilot (manual, кнопка Fix with Copilot)
	1.	UI → API: Event.fixEventWithCopilot(eventId)
	2.	Если issue нет → сначала создаёт issue (как выше в пункте F)
	3.	Проверяет наличие user authorization у текущего пользователя (или делегата):
	•	если нет → возвращает “need authorization” (и ссылку на OAuth)
	4.	Делает refresh → получает access token
	5.	Назначает Copilot на issue
	6.	Обновляет taskManagerItem.assignee='copilot'

⸻

H) Изменение списка доступных репозиториев (edit installation)

Ситуация: App установлен с доступом только к одному repo, нужно добавить второй.
	1.	В repo-picker нужного repo нет.
	2.	Hawk показывает CTA: Grant access to more repositories
	3.	CTA ведёт на:
	•	https://github.com/apps/<slug>/installations/<installation_id>
	4.	Пользователь в GitHub добавляет репозитории (Only selected repositories → select more).
	5.	Возвращается в Hawk и жмёт Refresh repositories.
	6.	UI → API снова делает GET /installation/repositories и показывает обновлённый список.
	7.	Пользователь выбирает новый repo → bind в проект.
