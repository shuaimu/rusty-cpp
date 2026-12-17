struct P {
    f: i32,
}

enum E {
    A,
    B(i32),
}

fn main() {
    let n = 3;
    for i in 0..n + 1 {
        println!("{}", i);
    }
    for i in -2..n - 4 {
        println!("{}", i);
    }
    let p = P { f: 2 };
    for i in 0..p.f {
        println!("{}", i + 100);
    }
    let mut i = 0;
    while {
        let mut k = 0;
        loop {
            k += 1;
            if k > 2 {
                break;
            }
        }
        k + i < 6
    } {
        i += 1;
        println!("{}", i + 200);
    }
    let mut j = 0;
    loop {
        j += 1;
        if j > 3 { break } else { continue }
    }
    println!("{}", j);
    let e = E::B(7);
    let v = match e {
        E::A => return,
        E::B(x) => x * 2,
    };
    println!("{}", v);
    let w = match v { 14 => 1, _ => 2 } + 10;
    println!("{}", w);
    let mut c = 0;
    c += match e { E::A => 1, E::B(_) => 2 } * 3;
    println!("{}", c);
    let z = if let E::B(q) = e { q } else { 0 } - 1;
    println!("{}", z);
}
