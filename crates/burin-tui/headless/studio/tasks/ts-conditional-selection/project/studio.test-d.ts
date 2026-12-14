import {expectType} from 'tsd';
import type {ArraySlice} from './index.d.ts';
import type {ConditionalPickDeep} from './index.d.ts';
expectType<{a:undefined}>({} as ConditionalPickDeep<{a:undefined;b:1},undefined>);
