// Drops, moves, boxes, shadowing and nested scopes.
struct Noisy {
    id: i32,
}

impl Drop for Noisy {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

struct Pair {
    first: Noisy,
    second: Box<Noisy>,
    count: u8,
}

impl Drop for Pair {
    fn drop(&mut self) {
        println!("{}", 100 + self.first.id);
        self.first.id = self.first.id + 1;
        *self.second = Noisy { id: 77 };
    }
}

fn make(id: i32) -> Noisy {
    Noisy { id: id }
}

fn consume(n: Noisy) -> i32 {
    n.id * 2
}

fn pick(c: bool, a: Noisy, b: Noisy) -> Noisy {
    if c { a } else { b }
}

fn main() {
    let a = make(1);
    let b = Box::new(make(2));
    let p = Pair { second: Box::new(make(3)), first: make(4), count: 0 };
    {
        let a = make(5);
        println!("{}", consume(a));
    }
    let mut q = pick(true, a, make(6));
    q.id = q.id + 10;
    println!("{}", q.id);
    let q = make(7);
    let mut bb: Box<Box<Noisy>> = Box::new(Box::new(make(8)));
    **bb = make(9);
    bb.id = bb.id + 1;
    println!("{}", bb.id);
    if p.count == 0 {
        println!("{}", true);
    } else if p.count == 1 {
        println!("{}", false);
    } else {
        println!("{}", p.count);
    }
    let n: i64 = 3;
    let n = n * n;
    println!("{}", n);
    println!("{}", b.id + q.id);
}
