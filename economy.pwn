/*
    =====================================================================
    Economy & Admin Gamemode (SA-MP / open.mp)
    Хранение данных: Y_INI (файлы), без БД
    Инклуды: a_samp, YSI\y_ini, sscanf2, zcmd
    ---------------------------------------------------------------------
    Возможности:
      - Регистрация / авторизация (пароль хэшируется)
      - Деньги: наличные + банк
      - Команды: /balance /pay /bank /deposit /withdraw
      - Админка: /setlevel /givemoney /kick /goto /gethere
    =====================================================================
*/

#include <a_samp>
#include <YSI_Coding\y_ini>
#include <sscanf2>
#include <zcmd>

// ------------------------- Константы -------------------------
#define DIALOG_REGISTER     (1)
#define DIALOG_LOGIN        (2)

#define PATH_USERS          "users/%s.ini"
#define START_MONEY         (5000)   // деньги при первой регистрации
#define MAX_LOGIN_ATTEMPTS  (3)

// уровни админки: 0 — игрок, 1+ — админ
#define ADMIN_MODERATOR     (1)
#define ADMIN_HEADADMIN     (4)

// магазин
#define MAX_ITEM_TYPES      (8)
#define ITEM_MEDKIT         (2)   // индекс аптечки в g_Items
#define DIALOG_SHOP_MAIN    (3)
#define DIALOG_SHOP_BUY     (4)
#define DIALOG_SHOP_SELL    (5)
#define DIALOG_SHOP_AMOUNT  (6)
#define DIALOG_INVENTORY    (7)

// работы
#define MAX_JOBS            (4)
#define JOB_NONE            (0)
#define DIALOG_JOB_LIST     (8)

// ------------------------- Данные игрока -------------------------
enum E_PLAYER_DATA
{
    bool:IsLogged,
    Password[129],   // хэш SHA-256 в hex (64 символа) + запас
    Cash,            // наличные
    Bank,            // на счету в банке
    AdminLevel,
    LoginAttempts,
    Inventory[MAX_ITEM_TYPES],
    JobType
}
new PlayerInfo[MAX_PLAYERS][E_PLAYER_DATA];

// ========================= МАГАЗИН — ДАННЫЕ =========================
enum E_ITEM { ItemName[32], BuyPrice, SellPrice }

static const g_Items[MAX_ITEM_TYPES][E_ITEM] = {
    {"Хлеб",        50,   30},
    {"Вода",         30,   15},
    {"Аптечка",     200,  120},
    {"Инструмент",  500,  300},
    {"Топливо",     150,   80},
    {"Металлолом",   80,   50},
    {"Ткань",       100,   60},
    {"Электроника", 800,  500}
};

new g_ShopItem[MAX_PLAYERS]; // выбранный товар (индекс)
new g_ShopMode[MAX_PLAYERS]; // 0 = покупка, 1 = продажа

// ========================= РАБОТЫ — ДАННЫЕ =========================
enum E_JOB { JName[32], JSalary, JItem, JItemAmt, JCooldownSec }

static const g_Jobs[MAX_JOBS][E_JOB] = {
    {"Шахтёр",    50,  5, 2, 60},   // $50 + 2 Металлолом каждые 60 сек
    {"Рыбак",     30,  0, 2, 45},   // $30 + 2 Хлеб каждые 45 сек
    {"Дровосек",  40,  6, 3, 50},   // $40 + 3 Ткань каждые 50 сек
    {"Таксист",  200, -1, 0, 90}    // $200 каждые 90 сек
};

new g_LastWork[MAX_PLAYERS]; // GetTickCount() последней работы (0 = ни разу)

// ============================================================
//                          ИНИЦИАЛИЗАЦИЯ
// ============================================================
public OnGameModeInit()
{
    SetGameModeText("Economy & Admin (Pawn)");
    AddPlayerClass(0, 1958.3783, 1343.1572, 15.3746, 269.1425, 0, 0, 0, 0, 0, 0);
    return 1;
}

public OnGameModeExit()
{
    // при выключении сервера сохраняем всех онлайн-игроков
    for (new i = 0; i < MAX_PLAYERS; i++)
        if (IsPlayerConnected(i) && PlayerInfo[i][IsLogged])
            SavePlayerData(i);
    return 1;
}

// ============================================================
//                     ПОДКЛЮЧЕНИЕ ИГРОКА
// ============================================================
public OnPlayerConnect(playerid)
{
    // обнуляем данные на всякий случай
    ResetPlayerData(playerid);

    new path[64], name[MAX_PLAYER_NAME];
    GetPlayerName(playerid, name, sizeof(name));
    format(path, sizeof(path), PATH_USERS, name);

    if (fexist(path))
    {
        // аккаунт есть -> читаем сохранённые данные (пароль, деньги) и просим войти
        ReadAccount(playerid);
        ShowPlayerDialog(playerid, DIALOG_LOGIN, DIALOG_STYLE_PASSWORD,
            "Авторизация",
            "Аккаунт найден.\nВведите пароль:",
            "Войти", "Выход");
    }
    else
    {
        // аккаунта нет -> регистрация
        ShowPlayerDialog(playerid, DIALOG_REGISTER, DIALOG_STYLE_PASSWORD,
            "Регистрация",
            "Добро пожаловать!\nПридумайте пароль для нового аккаунта:",
            "Создать", "Выход");
    }
    return 1;
}

public OnPlayerDisconnect(playerid, reason)
{
    if (PlayerInfo[playerid][IsLogged])
        SavePlayerData(playerid);
    ResetPlayerData(playerid);
    return 1;
}

public OnPlayerSpawn(playerid)
{
    // синхронизируем наличные с тем, что в аккаунте
    GivePlayerMoney(playerid, -GetPlayerMoney(playerid)); // обнулить
    GivePlayerMoney(playerid, PlayerInfo[playerid][Cash]);
    return 1;
}

// ============================================================
//                          ДИАЛОГИ
// ============================================================
public OnDialogResponse(playerid, dialogid, response, listitem, inputtext[])
{
    switch (dialogid)
    {
        case DIALOG_REGISTER:
        {
            if (!response) return Kick(playerid);

            if (strlen(inputtext) < 4 || strlen(inputtext) > 32)
            {
                ShowPlayerDialog(playerid, DIALOG_REGISTER, DIALOG_STYLE_PASSWORD,
                    "Регистрация",
                    "Пароль должен быть от 4 до 32 символов.\nПопробуйте снова:",
                    "Создать", "Выход");
                return 1;
            }

            // хэшируем пароль и сохраняем новый аккаунт
            SHA256_PassHash(inputtext, "salt_4815162342", PlayerInfo[playerid][Password],
                sizeof(PlayerInfo[playerid][Password]));

            PlayerInfo[playerid][Cash]        = START_MONEY;
            PlayerInfo[playerid][Bank]        = 0;
            PlayerInfo[playerid][AdminLevel]  = 0;
            PlayerInfo[playerid][IsLogged]    = true;

            SavePlayerData(playerid);
            GivePlayerMoney(playerid, START_MONEY);

            SendClientMessage(playerid, 0x33AA33FF,
                "Аккаунт создан! Стартовый капитал начислен.");
        }

        case DIALOG_LOGIN:
        {
            if (!response) return Kick(playerid);

            new hashed[129];
            SHA256_PassHash(inputtext, "salt_4815162342", hashed, sizeof(hashed));

            if (strcmp(hashed, PlayerInfo[playerid][Password]) == 0)
            {
                PlayerInfo[playerid][IsLogged] = true;
                GivePlayerMoney(playerid, PlayerInfo[playerid][Cash]);
                SendClientMessage(playerid, 0x33AA33FF, "Вы успешно вошли.");
            }
            else
            {
                PlayerInfo[playerid][LoginAttempts]++;
                if (PlayerInfo[playerid][LoginAttempts] >= MAX_LOGIN_ATTEMPTS)
                {
                    SendClientMessage(playerid, 0xAA3333FF,
                        "Слишком много попыток. Кик.");
                    return Kick(playerid);
                }
                ShowPlayerDialog(playerid, DIALOG_LOGIN, DIALOG_STYLE_PASSWORD,
                    "Авторизация",
                    "Неверный пароль!\nПопробуйте снова:",
                    "Войти", "Выход");
            }
        }

        case DIALOG_SHOP_MAIN:
        {
            if (!response) return 1;
            new str[600], line[80];
            if (listitem == 0)
            {
                strcat(str, "Товар\tЦена покупки\tЦена продажи\n");
                for (new i = 0; i < MAX_ITEM_TYPES; i++)
                {
                    format(line, sizeof(line), "%s\t$%d\t$%d\n",
                        g_Items[i][ItemName], g_Items[i][BuyPrice], g_Items[i][SellPrice]);
                    strcat(str, line);
                }
                ShowPlayerDialog(playerid, DIALOG_SHOP_BUY, DIALOG_STYLE_TABLIST_HEADERS,
                    "Магазин — Купить", str, "Купить", "Назад");
            }
            else
            {
                strcat(str, "Товар\tЦена продажи\tУ вас\n");
                for (new i = 0; i < MAX_ITEM_TYPES; i++)
                {
                    format(line, sizeof(line), "%s\t$%d\t%d шт.\n",
                        g_Items[i][ItemName], g_Items[i][SellPrice],
                        PlayerInfo[playerid][Inventory + i]);
                    strcat(str, line);
                }
                ShowPlayerDialog(playerid, DIALOG_SHOP_SELL, DIALOG_STYLE_TABLIST_HEADERS,
                    "Магазин — Продать", str, "Продать", "Назад");
            }
        }

        case DIALOG_SHOP_BUY:
        {
            if (!response)
            {
                ShowPlayerDialog(playerid, DIALOG_SHOP_MAIN, DIALOG_STYLE_LIST,
                    "Магазин", "Купить товар\nПродать товар", "Выбрать", "Закрыть");
                return 1;
            }
            g_ShopItem[playerid] = listitem;
            g_ShopMode[playerid] = 0;
            new title[64];
            format(title, sizeof(title), "Купить: %s ($%d за шт.)",
                g_Items[listitem][ItemName], g_Items[listitem][BuyPrice]);
            ShowPlayerDialog(playerid, DIALOG_SHOP_AMOUNT, DIALOG_STYLE_INPUT,
                title, "Введите количество:", "Купить", "Назад");
        }

        case DIALOG_SHOP_SELL:
        {
            if (!response)
            {
                ShowPlayerDialog(playerid, DIALOG_SHOP_MAIN, DIALOG_STYLE_LIST,
                    "Магазин", "Купить товар\nПродать товар", "Выбрать", "Закрыть");
                return 1;
            }
            new itemid = listitem;
            if (PlayerInfo[playerid][Inventory + itemid] <= 0)
            {
                SendClientMessage(playerid, 0xAA3333FF, "У вас нет этого товара.");
                return 1;
            }
            g_ShopItem[playerid] = itemid;
            g_ShopMode[playerid] = 1;
            new title[80];
            format(title, sizeof(title), "Продать: %s ($%d за шт., у вас: %d)",
                g_Items[itemid][ItemName], g_Items[itemid][SellPrice],
                PlayerInfo[playerid][Inventory + itemid]);
            ShowPlayerDialog(playerid, DIALOG_SHOP_AMOUNT, DIALOG_STYLE_INPUT,
                title, "Введите количество:", "Продать", "Назад");
        }

        case DIALOG_SHOP_AMOUNT:
        {
            if (!response) return 1;
            new amount = strval(inputtext);
            if (amount <= 0)
                return SendClientMessage(playerid, 0xAA3333FF, "Введите корректное количество.");

            new itemid = g_ShopItem[playerid];
            new msg[128];

            if (g_ShopMode[playerid] == 0) // покупка
            {
                new total = g_Items[itemid][BuyPrice] * amount;
                UpdateCashFromGame(playerid);
                if (PlayerInfo[playerid][Cash] < total)
                    return SendClientMessage(playerid, 0xAA3333FF, "Недостаточно наличных.");

                PlayerInfo[playerid][Cash] -= total;
                GivePlayerMoney(playerid, -total);
                PlayerInfo[playerid][Inventory + itemid] += amount;
                SavePlayerData(playerid);

                format(msg, sizeof(msg), "Куплено %d x %s за $%d.",
                    amount, g_Items[itemid][ItemName], total);
                SendClientMessage(playerid, 0x33AA33FF, msg);
            }
            else // продажа
            {
                if (PlayerInfo[playerid][Inventory + itemid] < amount)
                    return SendClientMessage(playerid, 0xAA3333FF, "Недостаточно товара в инвентаре.");

                new total = g_Items[itemid][SellPrice] * amount;
                PlayerInfo[playerid][Inventory + itemid] -= amount;
                PlayerInfo[playerid][Cash] += total;
                GivePlayerMoney(playerid, total);
                SavePlayerData(playerid);

                format(msg, sizeof(msg), "Продано %d x %s за $%d.",
                    amount, g_Items[itemid][ItemName], total);
                SendClientMessage(playerid, 0x33AA33FF, msg);
            }
        }

        case DIALOG_JOB_LIST:
        {
            if (!response) return 1;
            new jobType = listitem + 1; // 1..MAX_JOBS
            PlayerInfo[playerid][JobType] = jobType;
            SavePlayerData(playerid);
            new msg[96];
            format(msg, sizeof(msg), "Вы устроились: %s. Используйте /work для заработка.",
                g_Jobs[listitem][JName]);
            SendClientMessage(playerid, 0x33AA33FF, msg);
        }
    }
    return 1;
}

// ============================================================
//                    ЭКОНОМИКА — КОМАНДЫ
// ============================================================
CMD:balance(playerid, params[])
{
    if (!PlayerInfo[playerid][IsLogged])
        return SendClientMessage(playerid, 0xAA3333FF, "Сначала авторизуйтесь.");

    new msg[128];
    UpdateCashFromGame(playerid); // подтянуть актуальные наличные
    format(msg, sizeof(msg), "Наличные: $%d | Банк: $%d",
        PlayerInfo[playerid][Cash], PlayerInfo[playerid][Bank]);
    SendClientMessage(playerid, 0xFFFFFFFF, msg);
    return 1;
}

CMD:pay(playerid, params[])
{
    new targetid, amount;
    if (sscanf(params, "ud", targetid, amount))
        return SendClientMessage(playerid, 0xCCCCCCFF, "Использование: /pay [id] [сумма]");

    if (targetid == playerid || !IsPlayerConnected(targetid))
        return SendClientMessage(playerid, 0xAA3333FF, "Неверный игрок.");

    if (amount <= 0)
        return SendClientMessage(playerid, 0xAA3333FF, "Сумма должна быть положительной.");

    UpdateCashFromGame(playerid);
    if (PlayerInfo[playerid][Cash] < amount)
        return SendClientMessage(playerid, 0xAA3333FF, "Недостаточно наличных.");

    // перевод
    PlayerInfo[playerid][Cash]  -= amount;
    PlayerInfo[targetid][Cash]  += amount;
    GivePlayerMoney(playerid, -amount);
    GivePlayerMoney(targetid,  amount);

    new msg[128], pName[MAX_PLAYER_NAME], tName[MAX_PLAYER_NAME];
    GetPlayerName(playerid, pName, sizeof(pName));
    GetPlayerName(targetid, tName, sizeof(tName));

    format(msg, sizeof(msg), "Вы передали $%d игроку %s.", amount, tName);
    SendClientMessage(playerid, 0x33AA33FF, msg);
    format(msg, sizeof(msg), "Игрок %s передал вам $%d.", pName, amount);
    SendClientMessage(targetid, 0x33AA33FF, msg);
    return 1;
}

CMD:deposit(playerid, params[])
{
    new amount;
    if (sscanf(params, "d", amount))
        return SendClientMessage(playerid, 0xCCCCCCFF, "Использование: /deposit [сумма]");

    UpdateCashFromGame(playerid);
    if (amount <= 0 || PlayerInfo[playerid][Cash] < amount)
        return SendClientMessage(playerid, 0xAA3333FF, "Недостаточно наличных.");

    PlayerInfo[playerid][Cash] -= amount;
    PlayerInfo[playerid][Bank] += amount;
    GivePlayerMoney(playerid, -amount);

    new msg[96];
    format(msg, sizeof(msg), "Внесено $%d. На счету: $%d.",
        amount, PlayerInfo[playerid][Bank]);
    SendClientMessage(playerid, 0x33AA33FF, msg);
    return 1;
}

CMD:withdraw(playerid, params[])
{
    new amount;
    if (sscanf(params, "d", amount))
        return SendClientMessage(playerid, 0xCCCCCCFF, "Использование: /withdraw [сумма]");

    if (amount <= 0 || PlayerInfo[playerid][Bank] < amount)
        return SendClientMessage(playerid, 0xAA3333FF, "Недостаточно средств на счету.");

    PlayerInfo[playerid][Bank] -= amount;
    PlayerInfo[playerid][Cash] += amount;
    GivePlayerMoney(playerid, amount);

    new msg[96];
    format(msg, sizeof(msg), "Снято $%d. На счету осталось: $%d.",
        amount, PlayerInfo[playerid][Bank]);
    SendClientMessage(playerid, 0x33AA33FF, msg);
    return 1;
}

CMD:bank(playerid, params[])
{
    new msg[96];
    format(msg, sizeof(msg), "Банковский счёт: $%d", PlayerInfo[playerid][Bank]);
    SendClientMessage(playerid, 0xFFFFFFFF, msg);
    SendClientMessage(playerid, 0xCCCCCCFF, "Команды: /deposit /withdraw");
    return 1;
}

// ============================================================
//                   МАГАЗИН — КОМАНДЫ
// ============================================================
CMD:shop(playerid, params[])
{
    if (!PlayerInfo[playerid][IsLogged])
        return SendClientMessage(playerid, 0xAA3333FF, "Сначала авторизуйтесь.");

    ShowPlayerDialog(playerid, DIALOG_SHOP_MAIN, DIALOG_STYLE_LIST,
        "Магазин",
        "Купить товар\nПродать товар",
        "Выбрать", "Закрыть");
    return 1;
}

CMD:inv(playerid, params[])
{
    if (!PlayerInfo[playerid][IsLogged])
        return SendClientMessage(playerid, 0xAA3333FF, "Сначала авторизуйтесь.");

    new str[600], line[80];
    new bool:hasItems = false;
    strcat(str, "Название\tКол-во\tЦена продажи\n");
    for (new i = 0; i < MAX_ITEM_TYPES; i++)
    {
        if (PlayerInfo[playerid][Inventory + i] > 0)
        {
            format(line, sizeof(line), "%s\t%d шт.\t$%d\n",
                g_Items[i][ItemName],
                PlayerInfo[playerid][Inventory + i],
                g_Items[i][SellPrice]);
            strcat(str, line);
            hasItems = true;
        }
    }
    if (!hasItems)
        return SendClientMessage(playerid, 0xCCCCCCFF, "Инвентарь пуст. Загляните в /shop.");

    ShowPlayerDialog(playerid, DIALOG_INVENTORY, DIALOG_STYLE_TABLIST_HEADERS,
        "Мой инвентарь", str, "Закрыть", "");
    return 1;
}

CMD:useitem(playerid, params[])
{
    if (!PlayerInfo[playerid][IsLogged])
        return SendClientMessage(playerid, 0xAA3333FF, "Сначала авторизуйтесь.");

    if (PlayerInfo[playerid][Inventory + ITEM_MEDKIT] <= 0)
        return SendClientMessage(playerid, 0xAA3333FF, "У вас нет аптечки. Купите в /shop.");

    new Float:hp;
    GetPlayerHealth(playerid, hp);
    if (hp >= 100.0)
        return SendClientMessage(playerid, 0xCCCCCCFF, "Здоровье уже максимальное.");

    new Float:newHp = hp + 50.0;
    if (newHp > 100.0) newHp = 100.0;
    SetPlayerHealth(playerid, newHp);
    PlayerInfo[playerid][Inventory + ITEM_MEDKIT]--;
    SavePlayerData(playerid);
    SendClientMessage(playerid, 0x33AA33FF, "Аптечка использована. +50 HP.");
    return 1;
}

// ============================================================
//                   РАБОТЫ — КОМАНДЫ
// ============================================================
CMD:job(playerid, params[])
{
    if (!PlayerInfo[playerid][IsLogged])
        return SendClientMessage(playerid, 0xAA3333FF, "Сначала авторизуйтесь.");

    new str[400], line[80];
    strcat(str, "Профессия\tЗарплата\tИнтервал\n");
    for (new i = 0; i < MAX_JOBS; i++)
    {
        new reward[40];
        if (g_Jobs[i][JItem] >= 0)
            format(reward, sizeof(reward), "$%d + %d %s",
                g_Jobs[i][JSalary], g_Jobs[i][JItemAmt], g_Items[g_Jobs[i][JItem]][ItemName]);
        else
            format(reward, sizeof(reward), "$%d", g_Jobs[i][JSalary]);

        format(line, sizeof(line), "%s\t%s\t%d сек.\n",
            g_Jobs[i][JName], reward, g_Jobs[i][JCooldownSec]);
        strcat(str, line);
    }
    ShowPlayerDialog(playerid, DIALOG_JOB_LIST, DIALOG_STYLE_TABLIST_HEADERS,
        "Выбор профессии", str, "Устроиться", "Закрыть");
    return 1;
}

CMD:work(playerid, params[])
{
    if (!PlayerInfo[playerid][IsLogged])
        return SendClientMessage(playerid, 0xAA3333FF, "Сначала авторизуйтесь.");

    if (PlayerInfo[playerid][JobType] == JOB_NONE)
        return SendClientMessage(playerid, 0xCCCCCCFF, "У вас нет работы. Выберите в /job.");

    new jobIdx = PlayerInfo[playerid][JobType] - 1;
    new cooldownMs = g_Jobs[jobIdx][JCooldownSec] * 1000;

    if (g_LastWork[playerid] != 0 && GetTickCount() - g_LastWork[playerid] < cooldownMs)
    {
        new remaining = (cooldownMs - (GetTickCount() - g_LastWork[playerid])) / 1000 + 1;
        new msg[80];
        format(msg, sizeof(msg), "Подождите ещё %d сек. перед следующей работой.", remaining);
        return SendClientMessage(playerid, 0xAA3333FF, msg);
    }

    g_LastWork[playerid] = GetTickCount();

    new salary = g_Jobs[jobIdx][JSalary];
    PlayerInfo[playerid][Cash] += salary;
    GivePlayerMoney(playerid, salary);

    new msg[128];
    new itemIdx = g_Jobs[jobIdx][JItem];
    if (itemIdx >= 0)
    {
        new itemAmt = g_Jobs[jobIdx][JItemAmt];
        PlayerInfo[playerid][Inventory + itemIdx] += itemAmt;
        format(msg, sizeof(msg), "[%s] Получено: $%d и %d x %s.",
            g_Jobs[jobIdx][JName], salary, itemAmt, g_Items[itemIdx][ItemName]);
    }
    else
    {
        format(msg, sizeof(msg), "[%s] Получено: $%d.",
            g_Jobs[jobIdx][JName], salary);
    }
    SavePlayerData(playerid);
    SendClientMessage(playerid, 0x33AA33FF, msg);
    return 1;
}

CMD:quitjob(playerid, params[])
{
    if (!PlayerInfo[playerid][IsLogged])
        return SendClientMessage(playerid, 0xAA3333FF, "Сначала авторизуйтесь.");

    if (PlayerInfo[playerid][JobType] == JOB_NONE)
        return SendClientMessage(playerid, 0xCCCCCCFF, "У вас нет активной работы.");

    new msg[64];
    format(msg, sizeof(msg), "Вы уволились с работы: %s.",
        g_Jobs[PlayerInfo[playerid][JobType] - 1][JName]);
    PlayerInfo[playerid][JobType] = JOB_NONE;
    g_LastWork[playerid] = 0;
    SavePlayerData(playerid);
    SendClientMessage(playerid, 0xCCCCCCFF, msg);
    return 1;
}

// ============================================================
//                      АДМИНКА — КОМАНДЫ
// ============================================================
CMD:setlevel(playerid, params[])
{
    if (PlayerInfo[playerid][AdminLevel] < ADMIN_HEADADMIN)
        return SendClientMessage(playerid, 0xAA3333FF, "Недостаточно прав.");

    new targetid, level;
    if (sscanf(params, "ud", targetid, level))
        return SendClientMessage(playerid, 0xCCCCCCFF, "Использование: /setlevel [id] [уровень]");

    if (!IsPlayerConnected(targetid))
        return SendClientMessage(playerid, 0xAA3333FF, "Игрок не в сети.");

    PlayerInfo[targetid][AdminLevel] = level;
    SavePlayerData(targetid);

    new msg[96];
    format(msg, sizeof(msg), "Вам установлен уровень админки: %d", level);
    SendClientMessage(targetid, 0x33AA33FF, msg);
    return 1;
}

CMD:givemoney(playerid, params[])
{
    if (PlayerInfo[playerid][AdminLevel] < ADMIN_MODERATOR)
        return SendClientMessage(playerid, 0xAA3333FF, "Недостаточно прав.");

    new targetid, amount;
    if (sscanf(params, "ud", targetid, amount))
        return SendClientMessage(playerid, 0xCCCCCCFF, "Использование: /givemoney [id] [сумма]");

    if (!IsPlayerConnected(targetid))
        return SendClientMessage(playerid, 0xAA3333FF, "Игрок не в сети.");

    PlayerInfo[targetid][Cash] += amount;
    GivePlayerMoney(targetid, amount);

    new msg[96];
    format(msg, sizeof(msg), "Админ выдал вам $%d.", amount);
    SendClientMessage(targetid, 0x33AA33FF, msg);
    return 1;
}

CMD:kick(playerid, params[])
{
    if (PlayerInfo[playerid][AdminLevel] < ADMIN_MODERATOR)
        return SendClientMessage(playerid, 0xAA3333FF, "Недостаточно прав.");

    new targetid;
    if (sscanf(params, "u", targetid))
        return SendClientMessage(playerid, 0xCCCCCCFF, "Использование: /kick [id]");

    if (!IsPlayerConnected(targetid))
        return SendClientMessage(playerid, 0xAA3333FF, "Игрок не в сети.");

    SendClientMessage(targetid, 0xAA3333FF, "Вы были кикнуты администратором.");
    Kick(targetid);
    return 1;
}

CMD:goto(playerid, params[])
{
    if (PlayerInfo[playerid][AdminLevel] < ADMIN_MODERATOR)
        return SendClientMessage(playerid, 0xAA3333FF, "Недостаточно прав.");

    new targetid;
    if (sscanf(params, "u", targetid))
        return SendClientMessage(playerid, 0xCCCCCCFF, "Использование: /goto [id]");

    if (!IsPlayerConnected(targetid))
        return SendClientMessage(playerid, 0xAA3333FF, "Игрок не в сети.");

    new Float:x, Float:y, Float:z;
    GetPlayerPos(targetid, x, y, z);
    SetPlayerPos(playerid, x + 1.5, y, z);
    SendClientMessage(playerid, 0x33AA33FF, "Вы телепортированы к игроку.");
    return 1;
}

CMD:gethere(playerid, params[])
{
    if (PlayerInfo[playerid][AdminLevel] < ADMIN_MODERATOR)
        return SendClientMessage(playerid, 0xAA3333FF, "Недостаточно прав.");

    new targetid;
    if (sscanf(params, "u", targetid))
        return SendClientMessage(playerid, 0xCCCCCCFF, "Использование: /gethere [id]");

    if (!IsPlayerConnected(targetid))
        return SendClientMessage(playerid, 0xAA3333FF, "Игрок не в сети.");

    new Float:x, Float:y, Float:z;
    GetPlayerPos(playerid, x, y, z);
    SetPlayerPos(targetid, x + 1.5, y, z);
    SendClientMessage(targetid, 0x33AA33FF, "Вас телепортировал администратор.");
    return 1;
}

// ============================================================
//                   СОХРАНЕНИЕ / ЗАГРУЗКА (Y_INI)
// ============================================================
forward LoadPlayerData(playerid, name[], value[]);
public LoadPlayerData(playerid, name[], value[])
{
    INI_Int("Cash",       PlayerInfo[playerid][Cash]);
    INI_Int("Bank",       PlayerInfo[playerid][Bank]);
    INI_Int("AdminLevel", PlayerInfo[playerid][AdminLevel]);
    INI_Int("JobType",    PlayerInfo[playerid][JobType]);
    INI_String("Password", PlayerInfo[playerid][Password], 129);
    new invKey[12];
    for (new i = 0; i < MAX_ITEM_TYPES; i++)
    {
        format(invKey, sizeof(invKey), "Inv_%d", i);
        if (!strcmp(name, invKey))
            PlayerInfo[playerid][Inventory + i] = strval(value);
    }
    return 1;
}

stock SavePlayerData(playerid)
{
    new path[64], name[MAX_PLAYER_NAME];
    GetPlayerName(playerid, name, sizeof(name));
    format(path, sizeof(path), PATH_USERS, name);

    UpdateCashFromGame(playerid);

    new INI:file = INI_Open(path);
    INI_SetTag(file, "data");
    INI_WriteString(file, "Password",   PlayerInfo[playerid][Password]);
    INI_WriteInt(file,    "Cash",       PlayerInfo[playerid][Cash]);
    INI_WriteInt(file,    "Bank",       PlayerInfo[playerid][Bank]);
    INI_WriteInt(file,    "AdminLevel", PlayerInfo[playerid][AdminLevel]);
    INI_WriteInt(file,    "JobType",   PlayerInfo[playerid][JobType]);
    new invKey[12];
    for (new i = 0; i < MAX_ITEM_TYPES; i++)
    {
        format(invKey, sizeof(invKey), "Inv_%d", i);
        INI_WriteInt(file, invKey, PlayerInfo[playerid][Inventory + i]);
    }
    INI_Close(file);
    return 1;
}

// ============================================================
//                      ВСПОМОГАТЕЛЬНОЕ
// ============================================================
stock ResetPlayerData(playerid)
{
    PlayerInfo[playerid][IsLogged]      = false;
    PlayerInfo[playerid][Cash]          = 0;
    PlayerInfo[playerid][Bank]          = 0;
    PlayerInfo[playerid][AdminLevel]    = 0;
    PlayerInfo[playerid][LoginAttempts] = 0;
    PlayerInfo[playerid][Password][0]   = EOS;
    for (new i = 0; i < MAX_ITEM_TYPES; i++)
        PlayerInfo[playerid][Inventory + i] = 0;
    PlayerInfo[playerid][JobType] = JOB_NONE;
    g_ShopItem[playerid]  = 0;
    g_ShopMode[playerid]  = 0;
    g_LastWork[playerid]  = 0;
    return 1;
}

// синхронизирует поле Cash с реальными деньгами игрока в игре
stock UpdateCashFromGame(playerid)
{
    if (PlayerInfo[playerid][IsLogged])
        PlayerInfo[playerid][Cash] = GetPlayerMoney(playerid);
    return 1;
}

// загрузка аккаунта при входе (вызывается из OnPlayerConnect, если файл есть)
stock ReadAccount(playerid)
{
    new path[64], name[MAX_PLAYER_NAME];
    GetPlayerName(playerid, name, sizeof(name));
    format(path, sizeof(path), PATH_USERS, name);
    INI_ParseFile(path, "LoadPlayerData", .bExtra = true, .extra = playerid);
    return 1;
}
