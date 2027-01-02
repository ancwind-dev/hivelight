# Совместимость с другими модами

Всё общение с другими модами идёт через `Hivelight.API` (файл `shared/Hivelight/API.lua`). Остальное в таблице `Hivelight` внутреннее и может меняться между версиями.

## Обещание стабильности (API заморожен с 0.6.2)

- Функции, перечисленные ниже, **не меняют имя, аргументы и смысл** во всех следующих версиях Hivelight.
- Новые функции добавляются только с повышением `API.VERSION`. Перед вызовом функции из версии N проверяй `API.VERSION >= N`.
- Аргументы обработчиков (`fn(...)`) тоже заморожены. Новые аргументы могут появиться только в конце списка.
- Если функцию когда-нибудь придётся убрать, она сначала останется как пустая заглушка минимум на одну версию API.

| Версия API | Hivelight | Что добавлено |
|---|---|---|
| 1 | 0.1.0 | фазы, фильтр зомби, запрет сна, события сна и пробуждения |
| 2 | 0.6.2 | фильтр клеток, прибытие игрока, фильтр и поставщики гнёзд, команды «разбудить / усыпить / в гнездо», состояние зомби |

## Два пути подключения

### 1. Модуль совместимости внутри Hivelight

Для модов, авторы которых про Hivelight не знают. Один файл на мод:
`mod/42/media/lua/shared/Hivelight/Compat/<Имя>.lua` (или `client/…`, `server/…`, если код нужен только на одной стороне).

```lua
require "Hivelight/Compat"

Hivelight.Compat.define({
    id = "ExampleMod",
    mods = { "ExampleMod", "ExampleModB42" },   -- запуск, если включён ЛЮБОЙ из этих id
    init = function(API)
        -- зомби, которые на самом деле NPC этого мода, Hivelight не трогает
        API.addZombieFilter("ExampleMod", function(zombie)
            return zombie:getModData().ExampleModNPC == nil
        end)
    end,
})
```

- `init` вызывается один раз, после загрузки Lua всех модов, и только если нужный мод активен. В логе появляется `[compat] enabled: <id> (mod <id мода>)`.
- Для Java-модов, которые ставятся в папку игры, а в списке модов выключены, есть необязательное поле `detect = function() return true/false end` (вызывается в `pcall`). Модуль запускается, если включён мод из `mods` **или** `detect` вернул true; в логе `(detected)`.
- Ошибка в `init` пишется в лог и не ломает ни Hivelight, ни другие модули.
- К таблицам чужого мода обращайся через проверки (`if ExampleMod and ExampleMod.isNPC then`): у него может смениться версия. Глобальное имя чужого мода надо добавить в `tools/lua-globals.txt`, раздел «other mods».

### 2. Другой мод сам вызывает API

Без жёсткой зависимости, Hivelight может быть и не установлен:

```lua
Events.OnGameBoot.Add(function()
    local HL = Hivelight and Hivelight.API
    if not HL then return end
    HL.onPhaseChanged("MyMod", function(phase, old)
        if phase == HL.PHASE.NIGHT then MyMod.startNightEvents() end
    end)
    if HL.VERSION >= 2 then
        -- база игрока не гнездо
        HL.addNestFilter("MyMod", function(def) return not MyMod.isPlayerBase(def) end)
    end
end)
```

## Где работает

- **везде**: сервер, клиент, одиночная игра.
- **у владельца**: там, где решается судьба зомби. В одиночной игре это сама игра, в MP — клиент-владелец зомби (обычно ближайший игрок). Обработчики таких событий нужно регистрировать в `shared/` или `client/`, а не только на сервере.

`owner` во всех функциях — короткое имя (обычно id мода). Оно попадает в сообщения об ошибках и в лог.

## API v1

| Функция | Где | Что делает |
|---|---|---|
| `API.VERSION` | везде | версия API (сейчас 2) |
| `API.PHASE.DAY / DUSK / NIGHT / DAWN` | везде | имена фаз (`"day"`, `"dusk"`, `"night"`, `"dawn"`) |
| `API.getPhase()` | везде | текущая фаза (с настройкой «Непогода как ночь» может быть ночь и днём) |
| `API.isNight()` | везде | сумерки или ночь |
| `API.isDay()` | везде | день |
| `API.onPhaseChanged(owner, fn)` | везде | `fn(new, old, source)` при смене фазы |
| `API.forcePhase(owner, phase)` | сервер / SP | принудительная фаза (кровавая луна, ивенты); `nil` возвращает к часам. На клиенте MP возвращает `false` |
| `API.addZombieFilter(owner, fn)` | везде | `fn(zombie)` вернул `false`: Hivelight вообще не трогает этого зомби |
| `API.addSleepVeto(owner, fn)` | у владельца | `fn(zombie)` вернул `false`: зомби пока не засыпает (спросим позже снова) |
| `API.onZombieSleep(owner, fn)` | у владельца | `fn(zombie)` зомби уснул |
| `API.onZombieWake(owner, fn)` | у владельца | `fn(zombie, reason)` спящий зомби проснулся. `reason`: `"phase"`, `"noise"`, `"attacked"`, `"player"`, `"light"`, `"nest-mate"` или причина из `API.wakeZombie` |
| `API.isManaged(zombie)` | везде | управляет ли Hivelight этим зомби |

## API v2

| Функция | Где | Что делает |
|---|---|---|
| `API.addPlaceFilter(owner, fn)` | у владельца | `fn(square)` вернул `false`: Hivelight не переносит зомби на эту клетку мгновенно. Пешком зомби ходят как обычно |
| `API.playerArrived(owner, player, ms)` | у владельца | игрок только что куда-то прибыл: `ms` миллисекунд (по умолчанию 20 000) то, что он видит, не мешает мгновенным переносам, и зомби вокруг успевают попасть в гнёзда, пока прогружается мир. Большие телепорты (больше 60 клеток за раз) Hivelight замечает сам |
| `API.addNestFilter(owner, fn)` | у владельца | `fn(buildingDef)` вернул `false`: здание никогда не гнездо, ни для идущих, ни для мгновенных переносов (базы игроков, торговые посты, безопасные зоны). Вызывается часто, должен быть быстрым |
| `API.registerNestProvider(owner, fn)` | у владельца | свои места сна: `fn(x, y, z)` возвращает клетку (и необязательное имя для лога) или `nil`. Спрашивается раньше зданий, только для мгновенных переносов. Клетка должна быть пустой, вне поля зрения игроков и не запрещённой фильтром клеток, иначе пропускается. Зомби, уснувший там, не трогается до пробуждения, даже на улице. Ошибка в `fn` пишется в лог один раз |
| `API.wakeZombie(owner, zombie, reason)` | везде | разбудить как этап 2: зомби бодрствует не меньше 90 с и пока гонится, потом идёт в гнездо. `reason` уходит в `onZombieWake`. В MP чужой зомби пересылается владельцу. Возвращает `"local"` или `"server"` |
| `API.sleepZombie(owner, zombie)` | везде | усыпить на месте (та же пересылка) |
| `API.sendToNest(owner, zombie)` | везде | отправить пешком в ближайшее гнездо и усыпить там (та же пересылка) |
| `API.getZombieState(zombie)` | у владельца | `"asleep"`, `"walking"` (в гнездо или на улицу), `"woken"`, `"roaming"` (ночь), `"awake"` (ещё не обработан) или `nil`, если Hivelight его не трогает |
| `API.isAsleep(zombie)` | у владельца | `getZombieState(zombie) == "asleep"` |

Проверка в игре: панель отладки → «Самотесты» → «API для других модов». Тест на ближайшем зомби проверяет усыпление, пробуждение, состояние и причину в `onZombieWake`, а также фильтр зданий, фильтр клеток и поставщика гнёзд. Временные обработчики потом снимаются. Итог в логе: `[test] SELF-TEST RESULT: api N/M`.

## Готовые модули

| Мод | Файл | Что делает |
|---|---|---|
| Spawn Selector (Workshop 3772052709, `SpawnSelector`, проверено на 1.1.0) | `client/Hivelight/Compat/SpawnSelector.lua` | Появление в выбранной точке считается новым началом для этого игрока: 30 с зомби вокруг переносятся в дома даже у него на виду. Spawn Selector сам удаляет зомби в 20 клетках от точки появления (15 с) и в 30 клетках от точки ожидания. Туда мы зомби не переносим, иначе их просто удалят |
| Bandits V2 (Workshop 3268487204, `Bandits2`, файлы 42.22) | `shared/Hivelight/Compat/Bandits.lua` | Бандиты для игры — зомби, и Bandits сам ставит им `setUseless`. Модуль через `addZombieFilter` исключает всех, кого Bandits знает как бандита (мозг в `modData.brain`, переменная `Bandit`, данные кластеров, наряды `Naked*`). Зомби, ставший бандитом во время пути в гнездо, отпускается. С 2026-12-18: дома защитников Bandits (программа `Defend`) не гнёзда (`addNestFilter`), их не пополняет запас |
| Project A-Life (Workshop 3803984183, `ProjectALifeNPCs`, 1.5.4) | `shared/Hivelight/Compat/ProjectALife.lua` | NPC для игры — зомби-«оболочки», A-Life сам ставит им `setUseless`. Через `addZombieFilter` модуль исключает всех, кого `ProjectALife.Interop.isNpc` считает NPC. Орды A-Life (`HordeRelations.think`) будят спящих Hivelight, только если NPC рядом: 4 клетки, а в том же здании 8. Будит их при этом сам Hivelight, с причиной в логе |
| SMB They SEE You (Workshop 3609311749, `SIMBA_TheySEEyou`, 1.3.2) | `shared/Hivelight/Compat/SMBTheySeeYou.lua` | Мод озвучивает спринтеров и о сне не знает: спящие кричали бы из гнёзд, а крик (звук радиусом 40) будил бы их самих и соседей. `SMBTheySEEYouCore.isSprinter` обёрнута: спящий Hivelight для мода не спринтер, пока не проснётся. Крики бодрствующих не меняются и будят спящих, как любой громкий звук |
| Aftermath (Workshop 3861471562, `RiotAftermath`, 1.37.0) | `shared/Hivelight/Compat/Aftermath.lua` | Обстановка после беспорядков. Общих функций и данных нет, конфликтов по коду нет: зомби он только создаёт. Модуль пока ничего не меняет, а только мерит (при включённом «Отладочном логе»): время его работы и нашей в одних и тех же кадрах, длинные кадры, спящих внутри его раскладушек и мебели. Вместе в игре проверено в тестах 107–110: ошибок и конфликтов нет, рывки в езде есть и без Hivelight |
| PZ_Optimization (Workshop 3805285544, github xD3I/PZ_Optimization, исходники 2026-12-06, изменения до сборки 20261228-1449) | `shared/Hivelight/Compat/PZOptimization.lua` | Подмена классов игры на Java. Находится через `detect` (метод `getPerformance():getPzoptOption`), а не по id мода: после установки мод выключают. Конфликтов по коду нет (разбор в `RESEARCH.md`). Модуль пишет в лог настройки, влияющие на зомби и `OnZombieUpdate`, и предупреждает о двух опасных для нас |

## Внутренние события (для справки)

`Hivelight.Bus` — внутренняя шина: API регистрирует обработчики в ней. Пользоваться ей напрямую не нужно, имена могут меняться.

| Событие | Аргументы | Через API |
|---|---|---|
| `PhaseChanged` | `(new, old, source)` | `onPhaseChanged` |
| `ZombieFilter` | `(zombie)` → `false` = не трогать | `addZombieFilter` |
| `SleepVeto` | `(zombie)` → `false` = не засыпать | `addSleepVeto` |
| `ZombieSleep` / `ZombieWake` | `(zombie)` / `(zombie, reason)` | `onZombieSleep` / `onZombieWake` |
| `PlaceFilter` | `(square)` → `false` = не переносить сюда | `addPlaceFilter` |
| `NestFilter` | `(buildingDef)` → `false` = не гнездо | `addNestFilter` |
