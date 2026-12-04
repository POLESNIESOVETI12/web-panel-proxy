"""Account expiration and traffic windows. Counters remain cumulative."""
import calendar
import copy
from datetime import datetime,timezone
from decimal import Decimal,InvalidOperation
import time

RESET_PERIODS=('never','day','week','month')
AUTO_REASONS=('expired','traffic_limit')
FIELDS=('access_policy_present','expires_at','start_on_first_use','duration_days','traffic_limit_gb','traffic_reset')


class AccessError(ValueError):
    status=400
    code='access_policy'


def number(value,maximum,label):
    try:
        parsed=Decimal(str(value or '0').replace(',','.'))
        if not parsed.is_finite() or not 0<=parsed<=maximum:raise ValueError()
        return parsed
    except (InvalidOperation,TypeError,ValueError):raise AccessError(label) from None


def form_request(form):
    if str(form.get('access_policy_present',''))!='1':return {}
    return {key:form.get(key,'0' if key not in ('traffic_reset',) else 'never') for key in FIELDS}


def has_policy(record):
    return bool(record.get('expires_at') or record.get('start_on_first_use') or record.get('traffic_limit_bytes') or record.get('traffic_reset','never')!='never')


def counters_supported(protocols):return not any(p in ('naive','mieru','openflux') for p in protocols)


def totals(ids,state):
    return {key:sum(max(0,int(state.get(uid,{}).get(key,0) or 0)) for uid in set(ids)) for key in ('up','down')}


def usage(record,total):return max(0,total['up']+total['down']-int(record.get('traffic_quota_base',0) or 0))


def reset_base(record,total,now):
    record.update(traffic_quota_base=total['up']+total['down'],traffic_quota_base_up=total['up'],traffic_quota_base_down=total['down'],traffic_reset_at=int(now))


def period_totals(record,total):
    up=max(0,total['up']-int(record.get('traffic_quota_base_up',0) or 0))
    down=max(0,total['down']-int(record.get('traffic_quota_base_down',0) or 0))
    legacy=max(0,int(record.get('traffic_quota_base',0) or 0)-int(record.get('traffic_quota_base_up',0) or 0)-int(record.get('traffic_quota_base_down',0) or 0))
    removed=min(down,legacy);down-=removed;up=max(0,up-(legacy-removed))
    return {'up':up,'down':down}


def next_reset(anchor,period,now):
    if period=='never' or not anchor:return 0
    if period in ('day','week'):
        step=86400*(7 if period=='week' else 1)
        return int(anchor)+(max(0,(int(now)-int(anchor))//step)+1)*step
    start=datetime.fromtimestamp(anchor,timezone.utc);current=datetime.fromtimestamp(now,timezone.utc)
    months=max(0,(current.year-start.year)*12+current.month-start.month)
    def point(offset):
        year,month=divmod(start.year*12+start.month-1+offset,12);month+=1
        return int(start.replace(year=year,month=month,day=min(start.day,calendar.monthrange(year,month)[1])).timestamp())
    value=point(months)
    return value if value>now else point(months+1)


def update(record,request,total,protocols,now=None):
    """Patch policy fields only when the form marks them present."""
    if request.get('access_policy_present') not in (True,1,'1'):return
    now=int(time.time() if now is None else now)
    enabled=request.get('start_on_first_use',False)
    if enabled not in (True,False,'0','1',0,1):raise AccessError('Некорректный старт срока действия.')
    first=enabled in (True,'1',1)
    limit=number(request.get('traffic_limit_gb',Decimal(record.get('traffic_limit_bytes',0))/1024**3),100000,'Лимит трафика: от 0 до 100000 ГБ.')
    expiry=number(request.get('expires_at',record.get('expires_at',0)),4102444800,'Некорректная дата окончания.')
    days=number(request.get('duration_days',record.get('duration_days',0)),36500,'Срок: от 1 до 36500 дней.')
    reset=str(request.get('traffic_reset',record.get('traffic_reset','never')))
    if expiry!=int(expiry) or days!=int(days):raise AccessError('Дата и количество дней должны быть целыми числами.')
    if first and days<1:raise AccessError('Укажите количество дней после первого использования.')
    if reset not in RESET_PERIODS:raise AccessError('Выберите период сброса трафика.')
    if not counters_supported(protocols) and (first or limit or reset!='never'):
        raise AccessError('Для этого протокола доступна дата окончания; счётчики пользователя отсутствуют.')
    was_first=bool(record.get('start_on_first_use'))
    if first and not was_first:
        record.update(activated_at=0,first_use_baseline=total['up']+total['down'])
    elif not first:
        record.pop('activated_at',None);record.pop('first_use_baseline',None)
    activated=int(record.get('activated_at',0) or 0)
    if limit and not record.get('traffic_limit_bytes'):reset_base(record,total,now)
    record['expires_at']=activated+int(days)*86400 if first and activated else 0 if first else int(expiry)
    record.update(start_on_first_use=first,duration_days=int(days) if first else 0,traffic_limit_bytes=int(limit*1024**3))
    if reset!=record.get('traffic_reset','never') or first!=was_first:
        record['traffic_reset_anchor']=0 if first and not activated else now
        record['traffic_reset_next']=next_reset(record['traffic_reset_anchor'],reset,now)
    record['traffic_reset']=reset
    tick(record,total,now)


def set_enabled(record,enabled,total,now=None):
    now=int(time.time() if now is None else now)
    if enabled and int(record.get('expires_at',0) or 0) and now>=int(record['expires_at']):
        raise AccessError('Срок доступа истёк. Сначала продлите его в настройках клиента.')
    if enabled and record.get('disabled_reason')=='traffic_limit':reset_base(record,total,now)
    record['enabled']=bool(enabled);record.pop('disabled_reason',None);record.pop('traffic_limit_reached_at',None)


def tick(record,total,now):
    if record.get('start_on_first_use') and not record.get('activated_at'):
        if record.get('enabled',True) and total['up']+total['down']>int(record.get('first_use_baseline',0) or 0):
            record.update(activated_at=int(now),expires_at=int(now)+int(record['duration_days'])*86400,traffic_reset_anchor=int(now))
            record['traffic_reset_next']=next_reset(now,record.get('traffic_reset','never'),now)
    waiting=record.get('start_on_first_use') and not record.get('activated_at')
    period=record.get('traffic_reset','never')
    if period!='never' and not waiting:
        anchor=int(record.get('traffic_reset_anchor',0) or record.get('created_at',now) or now)
        record['traffic_reset_anchor']=anchor
        upcoming=int(record.get('traffic_reset_next',0) or next_reset(anchor,period,anchor))
        if upcoming<=now:
            reset_base(record,total,now);upcoming=next_reset(anchor,period,now)
        record['traffic_reset_next']=upcoming
    reason=''
    if int(record.get('expires_at',0) or 0) and now>=int(record['expires_at']):reason='expired'
    elif int(record.get('traffic_limit_bytes',0) or 0) and usage(record,total)>=int(record['traffic_limit_bytes']):reason='traffic_limit'
    if record.get('enabled',True) or record.get('disabled_reason') in AUTO_REASONS:
        record['enabled']=not bool(reason)
        if reason:record['disabled_reason']=reason
        else:record.pop('disabled_reason',None);record.pop('traffic_limit_reached_at',None)


def subscription_ids(data,sub):
    return set(sub.get('profile_ids',[]))|{u['id'] for u in data.get('users',[]) if u.get('subscription_id')==sub['id']}


def enforce(data,state,now=None):
    now=int(time.time() if now is None else now);after=copy.deepcopy(data)
    for user in after.get('users',[]):
        if not user.get('subscription_id') and user.get('id')!='primary':tick(user,totals([user['id']],state),now)
    for sub in after.get('subscriptions',[]):
        previous=sub.get('enabled',True);tick(sub,totals(subscription_ids(after,sub),state),now)
        if sub.get('enabled',True)!=previous:
            for user in after.get('users',[]):
                if user.get('subscription_id')==sub['id']:user['enabled']=sub['enabled']
    return after
